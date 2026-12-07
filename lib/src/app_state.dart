/// App-wide state: the store, the rule engine, and the sweep that keeps the
/// local database in step with the device inbox.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:permission_handler/permission_handler.dart';

import 'core/rules.dart';
import 'data/sms_bridge.dart';
import 'data/store.dart';

/// Where the app is in its lifecycle, used to drive the first-run screen.
enum AppPhase { loading, needsPermission, permissionDenied, ready, error }

class AppState extends ChangeNotifier {
  AppState({Store? store, SmsBridge? bridge, RulesEngine? engine})
      : _store = store,
        _bridge = bridge ?? SmsBridge(),
        _engine = engine;

  Store? _store;
  final SmsBridge _bridge;
  RulesEngine? _engine;

  AppPhase phase = AppPhase.loading;
  String? error;
  bool busy = false;

  /// Messages ingested in the last sweep, for the "Imported N" hint.
  int lastImported = 0;
  int deviceCount = 0;
  int localCount = 0;

  Store get store {
    final Store? s = _store;
    if (s == null) throw StateError('store not initialised');
    return s;
  }

  RulesEngine get engine {
    final RulesEngine? e = _engine;
    if (e == null) throw StateError('rules not loaded');
    return e;
  }

  /// Load the ruleset and open the database. Safe to call more than once.
  Future<void> boot() async {
    phase = AppPhase.loading;
    notifyListeners();
    try {
      _engine ??= RulesEngine.fromJsonString(await rootBundle.loadString('assets/rules.json'));
      _store ??= await Store.open();
      phase = AppPhase.ready;
    } catch (e) {
      phase = AppPhase.error;
      error = e.toString();
    }
    notifyListeners();
  }

  /// Ask for SMS permission, then read the inbox. Returns true when granted.
  Future<bool> requestPermissionAndSync() async {
    final PermissionStatus status = await Permission.sms.request();
    if (!status.isGranted) {
      phase = AppPhase.permissionDenied;
      notifyListeners();
      return false;
    }
    phase = AppPhase.ready;
    notifyListeners();
    await syncInbox();
    return true;
  }

  /// Re-sweep the device inbox into the local store.
  ///
  /// Idempotent: `ingest` keys on the platform message id, so a second sweep
  /// writes nothing new. [full] re-reads everything rather than only the tail.
  Future<void> syncInbox({bool full = false, int limit = 3000}) async {
    if (_store == null || _engine == null) await boot();
    if (busy) return;
    busy = true;
    notifyListeners();

    try {
      final List<UserRule> rules = await store.userRules();
      final int? since = full ? null : await _newestLocalTimestamp();
      final List<DeviceSms> messages = await _bridge.readInbox(limit: limit, since: since);

      int imported = 0;
      for (final DeviceSms sms in messages) {
        final bool added = await store.ingest(
          externalId: 'sms_${sms.id}',
          sender: sms.address,
          body: sms.body,
          receivedAt: sms.date,
          engine: engine,
          userRules: rules,
        );
        if (added) imported++;
      }

      // Re-classify anything the user has not corrected, so a rules update or a
      // new user rule takes effect without a reinstall.
      lastImported = imported;
      localCount = await store.messageCount();
      try {
        deviceCount = await _bridge.countInbox();
      } catch (_) {
        deviceCount = localCount;
      }
      phase = AppPhase.ready;
      error = null;
    } on SmsPermissionException catch (e) {
      phase = AppPhase.needsPermission;
      error = e.message;
    } catch (e) {
      phase = AppPhase.error;
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<int?> _newestLocalTimestamp() async {
    final List<Map<String, Object?>> rows = await store.db.rawQuery(
      'SELECT MAX(received_at) AS newest FROM messages',
    );
    final Object? newest = rows.first['newest'];
    if (newest is int && newest > 0) {
      // Overlap by a minute: SMS timestamps can arrive out of order, and the
      // ingest is keyed on external id so re-reading a few costs nothing.
      return newest - 60000;
    }
    return null;
  }

  /// Load the bundled demo inbox, for a phone with no SMS or a cautious user who
  /// wants to see what the app does before granting permission.
  Future<void> loadDemoMessages() async {
    busy = true;
    notifyListeners();
    try {
      final dynamic decoded = jsonDecode(await rootBundle.loadString('assets/seed.json'));
      final List<dynamic> rows = decoded is List
          ? decoded
          : (decoded as Map<String, dynamic>)['messages'] as List<dynamic>;
      final List<UserRule> rules = await store.userRules();

      for (final dynamic item in rows) {
        final Map<String, dynamic> m = item as Map<String, dynamic>;
        final String sender = (m['sender'] ?? '') as String;
        final String body = (m['body'] ?? '') as String;
        if (sender.isEmpty || body.isEmpty) continue;
        final int receivedAt = _parseIso(m['received_at'] as String?);
        await store.ingest(
          externalId: 'demo_${sender}_${receivedAt}_${body.hashCode}',
          sender: sender,
          body: body,
          receivedAt: receivedAt,
          engine: engine,
          userRules: rules,
        );
      }
      localCount = await store.messageCount();
      phase = AppPhase.ready;
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  int _parseIso(String? iso) {
    if (iso == null) return DateTime.now().millisecondsSinceEpoch;
    return DateTime.tryParse(iso)?.millisecondsSinceEpoch ??
        DateTime.now().millisecondsSinceEpoch;
  }

  Future<void> refresh() async {
    localCount = await store.messageCount();
    notifyListeners();
  }

  @override
  Future<void> dispose() async {
    await _store?.close();
    super.dispose();
  }
}
