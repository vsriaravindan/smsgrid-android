/// One-time codes must ring once.
///
/// `NotificationBridge.showNow()` had no caller at all: a live OTP only ever
/// appeared inside the app, behind an app the owner had no reason to open.
/// Wiring it up is the easy half. The hard half is the trap this app has already
/// fallen into once — a notification posted from something that runs on every
/// resume, so the same code rings again and again.
///
/// What is pinned here, against a real store and a faked platform channel:
///   * three live codes produce exactly one `notify`, for the soonest to expire;
///   * calling the notifier twice in a row posts once, then nothing;
///   * a quiet first sweep records the codes without ring for them, so a fresh
///     install does not announce the whole inbox;
///   * the notifications switch silences it completely.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/notifications.dart';
import 'package:smsgrid/src/data/store.dart';

const MethodChannel _kChannel = MethodChannel('app.smsgrid/notifications');

/// Records every `notify` the bridge sends, with its payload.
class _NotifyRecorder {
  final List<Map<Object?, Object?>> notifications = <Map<Object?, Object?>>[];

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kChannel, (MethodCall call) async {
      if (call.method == 'notify') {
        notifications.add(call.arguments as Map<Object?, Object?>);
      }
      return null;
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, null);
    });
  }
}

/// Three OTP messages, each with an 8-minute validity, arriving a minute apart
/// so "soonest to expire" is a real ordering and not a tie.
Future<Store> seedCodes() async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  addTearDown(store.close);
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int now = DateTime.now().millisecondsSinceEpoch;
  const List<String> senders = <String>['VM-HDFCBK', 'VM-ICICIB', 'VM-AXISBK'];
  const List<String> codes = <String>['482913', '731455', '906120'];
  for (int i = 0; i < 3; i++) {
    await store.ingest(
      externalId: 'otp_$i',
      sender: senders[i],
      body: '${codes[i]} is your OTP for login to net banking. '
          'Valid for 8 minutes. Do not share it with anyone.',
      // Oldest first: index 0 arrived two minutes ago, so it expires soonest.
      receivedAt: now - (2 - i) * 60000,
      read: true,
      engine: engine,
    );
  }
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('three live codes produce exactly one notification, for the soonest',
      () async {
    final _NotifyRecorder recorder = _NotifyRecorder()..install();
    final Store store = await seedCodes();
    final AppState state = AppState(
      store: store,
      engine: RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()),
      notifications: NotificationBridge(channel: _kChannel),
    );

    final List<Map<String, Object?>> live = await store.recentlyLiveCodes(
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    expect(live, hasLength(3), reason: 'the fixture must actually hold three live codes');

    await state.notifyLiveCodes();

    expect(recorder.notifications, hasLength(1),
        reason: 'a burst of codes must not bury the shade');
    final Map<Object?, Object?> first = recorder.notifications.single;
    expect(first['body'], startsWith('482913'),
        reason: 'the code expiring soonest is the one worth announcing');
    expect(first['title'], 'Code from VM-HDFCBK');
    expect(first['channel'], 'smsgrid_otp');
    expect(first['code'], '482913',
        reason: 'native needs the bare code for the notification Copy action');
    expect(first['expiresAt'], isA<int>());

    state.dispose();
  });

  test('a second call posts nothing: a resume must not re-ring the same code',
      () async {
    final _NotifyRecorder recorder = _NotifyRecorder()..install();
    final Store store = await seedCodes();
    final AppState state = AppState(
      store: store,
      engine: RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()),
      notifications: NotificationBridge(channel: _kChannel),
    );

    await state.notifyLiveCodes();
    expect(recorder.notifications, hasLength(1));

    // This is the shape of the old bug: `resume()` runs on every foreground, and
    // it used to re-post. Twice more, and the shade still holds one.
    await state.notifyLiveCodes();
    await state.notifyLiveCodes();
    expect(recorder.notifications, hasLength(1),
        reason: 'the same code rang again on a later call');

    // A genuinely new code still gets through: the dedupe is per code, not a
    // mute switch. Two minutes, so it sorts ahead of the three already rung —
    // the query caps at three and would otherwise drop it on the floor.
    await store.ingest(
      externalId: 'otp_new',
      sender: 'VM-SBIBNK',
      body: '551234 is your OTP for a payment of Rs 1,200. Valid for 2 minutes.',
      receivedAt: DateTime.now().millisecondsSinceEpoch,
      read: true,
      engine: RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()),
    );
    await state.notifyLiveCodes();
    expect(recorder.notifications, hasLength(2));
    expect('${recorder.notifications.last['body']}', startsWith('551234'));

    state.dispose();
  });

  test('a silent sweep records the live codes without ringing for them', () async {
    final _NotifyRecorder recorder = _NotifyRecorder()..install();
    final Store store = await seedCodes();
    final AppState state = AppState(
      store: store,
      engine: RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()),
      notifications: NotificationBridge(channel: _kChannel),
    );

    // The first sweep after install: everything already on the phone is old news.
    await state.notifyLiveCodes(silent: true);
    expect(recorder.notifications, isEmpty,
        reason: 'a fresh install must not announce codes it did not see arrive');

    // …and having been recorded, those codes stay quiet afterwards.
    await state.notifyLiveCodes();
    expect(recorder.notifications, isEmpty);

    state.dispose();
  });

  test('the notifications switch silences codes entirely', () async {
    final _NotifyRecorder recorder = _NotifyRecorder()..install();
    final Store store = await seedCodes();
    final AppState state = AppState(
      store: store,
      engine: RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()),
      notifications: NotificationBridge(channel: _kChannel),
    );
    await store.setSetting('notify_enabled', 'false');
    state.notificationsEnabled = false;

    await state.notifyLiveCodes();
    expect(recorder.notifications, isEmpty);

    state.dispose();
  });
}
