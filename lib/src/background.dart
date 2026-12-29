/// Headless ingest for SMS that arrives while the UI is closed.
///
/// The native receivers persist the raw SMS in SharedPreferences and start a
/// second, windowless FlutterEngine running [backgroundMain]. That engine
/// registers the sqflite plugin, opens the same database and runs the one Dart
/// parser — so an OTP notification, a bill alarm and a card payment all happen
/// on arrival instead of waiting for the next app launch.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'core/rules.dart';
import 'data/sms_bridge.dart';
import 'data/store.dart';

/// Entry point invoked by `BackgroundIngest.kt`. Keep the name in sync.
@pragma('vm:entry-point')
void backgroundMain() {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(_runBackground());
}

const MethodChannel _bg = MethodChannel('app.smsgrid/background');

/// The background ingest body, exposed for tests against a fake channel.
Future<void> runBackgroundIngestForTest({
  required Future<List<Map<String, Object?>>> Function() drain,
  required Future<void> Function(Map<String, Object?> call) notifyCode,
  required Future<void> Function(Map<String, Object?> call) notifyMessage,
  required Future<void> Function(List<Map<String, Object?>> alarms) sync,
  required Future<void> Function(Map<String, Object?> widget) updateWidget,
  Future<String> Function()? loadRules,
  Store? store,
  void Function()? onDone,
}) async {
  final Store s = store ?? await Store.open();
  // Tracked outside the try so a failure anywhere after the queue was drained
  // can still alert the owner on every message that has not been announced.
  // Draining removes the queue, so without this an exception between drain and
  // notify lost the alert entirely.
  List<DeviceSms> arrivals = const <DeviceSms>[];
  final Set<String> alerted = <String>{};
  try {
    final RulesEngine engine = RulesEngine.fromJsonString(
      await (loadRules?.call() ??
          rootBundle.loadString('assets/rules.json')),
    );
    final List<Map<String, Object?>> raw = await drain();
    if (raw.isEmpty) {
      onDone?.call();
      return;
    }
    arrivals = raw
        .where((Map<String, Object?> m) => '${m['body'] ?? ''}'.isNotEmpty)
        .map((Map<String, Object?> m) => DeviceSms.fromMap(m))
        .toList();
    if (arrivals.isEmpty) {
      onDone?.call();
      return;
    }
    final List<UserRule> rules = await s.userRules();
    await s.ingestMany(
      <SmsRecord>[
        for (final DeviceSms sms in arrivals)
          SmsRecord(
            externalId: 'sms_${sms.id}',
            sender: sms.address,
            body: sms.body,
            receivedAt: sms.date,
            read: sms.read,
            sim: sms.sim,
          ),
      ],
      engine: engine,
      userRules: rules,
    );
    await s.resolveDeliveredParcels();
    await s.advanceRecurringReminders();
    // Snapshots persisted before this SMS arrived stay in place: they are the
    // cold start's instant paint, and the Money/Tracker tabs always verify
    // against the database silently right after showing them (stale-while-
    // revalidate). Clearing here would bring the spinner back on every morning
    // after the overnight SMS.

    final bool enabled = (await s.getSetting('notify_enabled')) != 'false';
    final int now = DateTime.now().millisecondsSinceEpoch;
    if (enabled) {
      final Set<int> notified = <int>{
        for (final String part
            in (await s.getSetting('notified_codes') ?? '').split(','))
          if (int.tryParse(part) != null) int.parse(part),
      };
      for (final DeviceSms sms in arrivals) {
        final List<Map<String, Object?>> codes = await s.db.rawQuery('''
          SELECT c.id, c.code, c.purpose, c.expires_at
            FROM codes c JOIN messages m ON m.id = c.message_id
           WHERE m.external_id = ? AND c.used = 0
             AND c.expires_at IS NOT NULL AND c.expires_at > ?
           ORDER BY c.expires_at ASC
        ''', <Object?>['sms_${sms.id}', now]);
        final List<Map<String, Object?>> urgent = codes
            .where((Map<String, Object?> c) =>
                ((c['expires_at'] as num?)?.toInt() ?? now) - now <=
                kOtpNotifyWindowMs)
            .toList();
        if (urgent.isNotEmpty) {
          final Map<String, Object?> c = urgent.first;
          final int id = ((c['id'] as num?) ?? 0).toInt();
          if (id != 0 && notified.add(id)) {
            await s.setSetting('notified_codes', notified.join(','));
            final String sender = sms.address;
            final int expires = ((c['expires_at'] as num?) ?? now).toInt();
            final int minutes = ((expires - now) / 60000).ceil().clamp(1, 99);
            await notifyCode(<String, Object?>{
              'id': id,
              'title': sender.isEmpty ? 'One-time code' : 'Code from $sender',
              'body': '${c['code']} · valid for $minutes min',
              'code': '${c['code'] ?? ''}',
              'expiresAt': expires,
              'sender': sender,
            });
          }
          alerted.add(sms.id);
        } else {
          final Map<String, Object?>? codeRow =
              codes.isEmpty ? null : codes.first;
          await notifyMessage(<String, Object?>{
            'sender': sms.address,
            'body': sms.body,
            'date': sms.date,
            if (codeRow != null) 'code': '${codeRow['code'] ?? ''}',
            if (codeRow != null)
              'expiresAt': (codeRow['expires_at'] as num?)?.toInt() ?? 0,
          });
          alerted.add(sms.id);
        }
      }
    }

    // Home-screen widget: soonest live code, or a clear "none" state.
    final List<Map<String, Object?>> live = await s.activeCodes(nowMs: now);
    if (live.isEmpty) {
      await updateWidget(<String, Object?>{
        'code': '',
        'sender': '',
        'purpose': '',
        'expiresAt': 0,
      });
    } else {
      final Map<String, Object?> c = live.first;
      await updateWidget(<String, Object?>{
        'code': '${c['code'] ?? ''}',
        'sender': '${c['sender'] ?? ''}',
        'purpose': '${c['purpose'] ?? ''}',
        'expiresAt': (c['expires_at'] as num?)?.toInt() ?? 0,
      });
    }

    if (enabled) {
      final List<Map<String, Object?>> rows = await s.schedulableReminders();
      final List<Map<String, Object?>> alarms = <Map<String, Object?>>[];
      for (final Map<String, Object?> r in rows) {
        final int? at = (r['notify_at'] as num?)?.toInt();
        if (at == null) continue;
        final int? due = (r['due_at'] as num?)?.toInt();
        alarms.add(<String, Object?>{
          'id': (r['id'] as num).toInt(),
          'at': at,
          'title': (r['title'] as String?) ?? 'Reminder',
          'body': due == null ? 'SMSGrid reminder' : 'Due ${_formatDue(due)}',
        });
      }
      await sync(alarms);
    }
  } catch (_) {
    // Parsing or scheduling failed after the queue had already been drained.
    // The raw message is still worth an alert: send a plain notification for
    // any arrival that has not been announced yet, then let the caller report
    // the failure so native can also fall back on anything still queued.
    for (final DeviceSms sms in arrivals) {
      if (!alerted.add(sms.id)) continue;
      try {
        await notifyMessage(<String, Object?>{
          'sender': sms.address,
          'body': sms.body,
          'date': sms.date,
        });
      } catch (_) {}
    }
    rethrow;
  } finally {
    if (store == null) await s.close();
    onDone?.call();
  }
}

Future<void> _runBackground() async {
  try {
    await runBackgroundIngestForTest(
      drain: () async {
        final List<dynamic>? raw = await _bg.invokeMethod<List<dynamic>>('drainQueue');
        if (raw == null) return const <Map<String, Object?>>[];
        return <Map<String, Object?>>[
          for (final dynamic row in raw)
            if (row is Map) Map<String, Object?>.from(row),
        ];
      },
      notifyCode: (Map<String, Object?> call) =>
          _bg.invokeMethod<void>('notifyCode', call),
      notifyMessage: (Map<String, Object?> call) =>
          _bg.invokeMethod<void>('notifyMessage', call),
      sync: (List<Map<String, Object?>> alarms) =>
          _bg.invokeMethod<void>('sync', <String, Object?>{'alarms': alarms}),
      updateWidget: (Map<String, Object?> w) =>
          _bg.invokeMethod<void>('updateWidget', w),
    );
  } catch (_) {
    // A failure after the queue was drained must still alert the owner: native
    // sees `failed` and falls back to a plain message notification for whatever
    // is still queued.
    try {
      await _bg.invokeMethod<void>('done', <String, Object?>{'failed': true});
    } catch (_) {}
    return;
  }
  try {
    await _bg.invokeMethod<void>('done');
  } catch (_) {}
}

String _formatDue(int epochMs) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  final String hour = (d.hour % 12 == 0 ? 12 : d.hour % 12).toString();
  final String minute = d.minute.toString().padLeft(2, '0');
  return '${d.day} ${months[d.month - 1]}, $hour:$minute ${d.hour < 12 ? 'am' : 'pm'}';
}
