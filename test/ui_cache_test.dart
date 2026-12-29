/// Cold-start paint cache for Money and Tracker.
///
/// The app killed and reopened must show the last-rendered figures at once (no
/// spinner) and verify them silently; and no write path may leave a stale
/// snapshot behind (restore, erase, demo change, background ingest, re-sort).
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/money_screen.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

import 'render_screens.dart' as render;

const MethodChannel _kSmsChannel = MethodChannel('app.smsgrid/sms');
const MethodChannel _kPermissionChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');

Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _waitForSnapshot(WidgetTester tester, Store store, String key) async {
  await tester.runAsync(() async {
    for (int i = 0; i < 100; i++) {
      if (await store.getSetting('$kUiCachePrefix$key') != null) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  });
}

/// Seed a tiny realistic ledger: salary credit (payday + balance), a bill, and
/// a subscription so both Money and Tracker have real content.
Future<void> _seed(Store store, RulesEngine engine) async {
  final int now = DateTime.now().millisecondsSinceEpoch;
  Future<void> send(String id, String sender, String body, int at) => store.ingest(
        externalId: id,
        sender: sender,
        body: body,
        receivedAt: at,
        engine: engine,
      );
  await send('salary', 'VM-ICICIB',
      'Rs 50,000.00 credited to A/c XX4321 by Salary. Avl Bal Rs 80,000.00.',
      now - 5 * 86400000);
  await send('bill', 'VM-SBIIB',
      'Your SBI credit card bill of Rs 12,480 is due on 15 Jan 2027. '
      'Pay now to avoid late fees.', now - 3600000);
  await send('nflx1', 'VM-HDFCBK',
      'Rs 649.00 debited from A/c XX4321 at NETFLIX. Avl Bal Rs 79,351.00.',
      now - 44 * 86400000);
  await send('nflx2', 'VM-HDFCBK',
      'Rs 649.00 debited from A/c XX4321 at NETFLIX. Avl Bal Rs 78,702.00.',
      now - 14 * 86400000);
}

void _installBootMocks() {
  final TestDefaultBinaryMessenger messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
    switch (call.method) {
      case 'smsRoleReport':
        return <String, Object?>{
          'sdk': 35,
          'package': 'app.smsgrid.smsgrid',
          'isDefault': true,
          'currentDefaultSms': 'app.smsgrid.smsgrid',
        };
      case 'isDefaultSmsApp':
        return true;
      case 'canRequestDefaultSmsApp':
        return true;
      case 'consumeOpenIntent':
      case 'consumeComposeIntent':
        return null;
      case 'notificationsEnabled':
        return true;
      default:
        return null;
    }
  });
  messenger.setMockMethodCallHandler(_kPermissionChannel, (MethodCall call) async {
    if (call.method == 'checkPermissionStatus') return 1;
    return <Object?, Object?>{};
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(_kSmsChannel, null);
    messenger.setMockMethodCallHandler(_kPermissionChannel, null);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  test('clearUiCache removes snapshot rows only, never preferences', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_cache_unit_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/u.db');
    addTearDown(store.close);
    await store.setSetting('${kUiCachePrefix}money:30', '{"a":1}');
    await store.setSetting('${kUiCachePrefix}tracker', '{}');
    await store.setSetting('theme_mode', 'dark');
    // A key whose underscores the prefix would wildcard-match if LIKE were used.
    await store.setSetting('uiXcache_v1:other', 'keep');

    await store.clearUiCache();

    expect(await store.getSetting('${kUiCachePrefix}money:30'), isNull);
    expect(await store.getSetting('${kUiCachePrefix}tracker'), isNull);
    expect(await store.getSetting('theme_mode'), 'dark');
    expect(await store.getSetting('uiXcache_v1:other'), 'keep');
  });

  test('onDataReplaced clears memory and disk snapshots and bumps dataVersion', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_cache_replace_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/r.db');
    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);
    _installBootMocks();
    state.phase = AppPhase.ready;
    state.putUiCache('tracker', <String, Object?>{'items': <Object?>[]});
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(await store.getSetting('${kUiCachePrefix}tracker'), isNotNull);
    final int before = state.dataVersion;

    await state.onDataReplaced();

    expect(state.cachedUi('tracker'), isNull);
    expect(await store.getSetting('${kUiCachePrefix}tracker'), isNull);
    expect(state.dataVersion, greaterThan(before),
        reason: 'kept-alive tabs must be told to reload');
  });

  testWidgets('a corrupt snapshot is ignored at boot and the screen loads normally',
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    _installBootMocks();
    final Store store = (await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_cache_corrupt_');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/c.db');
      await s.setSetting('${kUiCachePrefix}money:30', '{not valid json');
      return s;
    }))!;
    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);
    await tester.runAsync(() => state.boot());

    expect(state.cachedUi('money:30'), isNull);
    await tester.pumpWidget(render.wrap(
      Builder(builder: (_) => MoneyScreen(state: state)),
      Skin.darkSkin,
    ));
    await _settle(tester);
    expect(find.byType(MoneyScreen), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('cold start paints Money and Tracker from the previous session with no spinner',
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    _installBootMocks();

    final String path = (await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_cache_cold_');
      addTearDown(() => dir.delete(recursive: true));
      return '${dir.path}/cold.db';
    }))!;

    // ----- session 1: the screens load from the database and persist snapshots
    final Store store1 = (await tester.runAsync(() async {
      final Store s = await Store.open(path: path);
      await _seed(s, engine);
      return s;
    }))!;
    final AppState state1 = AppState(store: store1, engine: engine);
    state1.phase = AppPhase.ready;

    await tester.pumpWidget(render.wrap(
      Builder(builder: (_) => MoneyScreen(state: state1)),
      Skin.darkSkin,
    ));
    await _settle(tester);
    expect(find.text('IN YOUR ACCOUNTS'), findsOneWidget);
    await _waitForSnapshot(tester, store1, 'money:30');

    await tester.pumpWidget(render.wrap(
      Builder(builder: (_) => RemindersScreen(state: state1)),
      Skin.darkSkin,
    ));
    await _settle(tester);
    expect(find.text('SAFE TO SPEND'), findsOneWidget);
    await _waitForSnapshot(tester, store1, 'tracker');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    state1.dispose();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));

    // ----- session 2: the app was fully closed and reopened
    final Store store2 = (await tester.runAsync(() => Store.open(path: path)))!;
    final AppState state2 = AppState(store: store2, engine: engine);
    await tester.runAsync(() => state2.boot());
    expect(state2.cachedUi('money:30'), isNotNull);
    expect(state2.cachedUi('tracker'), isNotNull);

    // Money: FIRST frame, before any database query can complete (the test's
    // fake-async zone does not let sqflite futures resolve without runAsync),
    // must already show the snapshot — no spinner.
    await tester.pumpWidget(render.wrap(
      Builder(builder: (_) => MoneyScreen(state: state2)),
      Skin.darkSkin,
    ));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'cold-start Money must paint from its snapshot, not spin');
    expect(find.text('IN YOUR ACCOUNTS'), findsOneWidget);

    // Tracker: same.
    await tester.pumpWidget(render.wrap(
      Builder(builder: (_) => RemindersScreen(state: state2)),
      Skin.darkSkin,
    ));
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'cold-start Tracker must paint from its snapshot, not spin');
    expect(find.text('SAFE TO SPEND'), findsOneWidget);

    // The silent verification against the database still completes and keeps
    // the same real figures on screen.
    await _settle(tester);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('SAFE TO SPEND'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    state2.dispose();
  });
}
