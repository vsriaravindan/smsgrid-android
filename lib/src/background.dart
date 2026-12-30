/// Headless ingest for SMS that arrives while the UI is closed.
///
/// The native receivers alert immediately in Kotlin ([Notifier.notifyArrival])
/// and persist the raw SMS; then a windowless FlutterEngine runs
/// [backgroundMain]. That engine registers the sqflite plugin, opens the same
/// database and runs the one Dart parser — so OTP rows, money, bills, cards,
/// delivery/reminder state and the home-screen widget all update on arrival
/// instead of waiting for the next app launch. It posts no notification: the
/// receiver already did, and a second alert would double every card.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'core/reminder_body.dart';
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
  required Future<void> Function(List<Map<String, Object?>> alarms) sync,
  required Future<void> Function(Map<String, Object?> widget) updateWidget,
  Future<String> Function()? loadRules,
  Store? store,
  void Function()? onDone,
}) async {
  final Store s = store ?? await Store.open();
  try {
    final RulesEngine engine = RulesEngine.fromJsonString(
      await (loadRules?.call() ??
          rootBundle.loadString('assets/rules.json')),
    );
    final List<Map<String, Object?>> raw = await drain();
    if (raw.isEmpty) return;
    final List<DeviceSms> arrivals = raw
        .where((Map<String, Object?> m) => '${m['body'] ?? ''}'.isNotEmpty)
        .map((Map<String, Object?> m) => DeviceSms.fromMap(m))
        .toList();
    if (arrivals.isEmpty) return;
    final List<UserRule> rules = await s.userRules();
    await s.ingestMany(
      <SmsRecord>[
        for (final DeviceSms sms in arrivals)
          SmsRecord(
            externalId: sms.direction == 'out'
                ? sms.id
                : 'sms_${sms.id}',
            sender: sms.address,
            body: sms.body,
            receivedAt: sms.date,
            direction: sms.direction,
            read: sms.read,
            sim: sms.sim,
          ),
      ],
      engine: engine,
      userRules: rules,
    );
    await s.resolveDeliveredParcels();
    await s.advanceRecurringReminders();

    final int now = DateTime.now().millisecondsSinceEpoch;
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

    final bool enabled =
        (await s.getSetting('notify_enabled')) != 'false' &&
        (await s.getSetting('notify_reminders')) != 'false';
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
          'body': reminderNotificationBody(
            r,
            dueText: due == null ? '' : 'Due ${_formatDue(due)}',
          ),
        });
      }
      await sync(alarms);
    }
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
      sync: (List<Map<String, Object?>> alarms) =>
          _bg.invokeMethod<void>('sync', <String, Object?>{'alarms': alarms}),
      updateWidget: (Map<String, Object?> w) =>
          _bg.invokeMethod<void>('updateWidget', w),
    );
  } catch (_) {
    // The alert was already posted by the receiver; just release the engine
    // and leave whatever is still queued for the next arrival or app open.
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
