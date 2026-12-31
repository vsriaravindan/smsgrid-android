/// Post-departure journey greeting: the countdown ends in a tick mark and a
/// warm "Hope you had a pleasant journey!" card, also shown when the app is
/// reopened within two days of departure. Dismissal persists.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/extract.dart' show kIstOffsetMs;
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';

late RulesEngine engine;

Future<Store> freshStore() async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_greeting');
  addTearDown(() => dir.delete(recursive: true));
  final Store store = await Store.open(path: '${dir.path}/db.sqlite');
  addTearDown(store.close);
  return store;
}

String _istDateTime(int epochMs) {
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch(epochMs + kIstOffsetMs, isUtc: true);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${d.year} ${two(d.hour)}:${two(d.minute)}';
}

String _irctcBody(int dueAt, {String pnr = '1013097149'}) => '''
PNR $pnr
Train : 16866 UZHAVAN EXPRESS
Journey Dt : ${_istDateTime(dueAt)}
BoardingStn : TJ
ReservedUpTo : MS
CLASS : SL
P1 : Booking Status : GNWL/65/GN ; Current Status : GNWL/65/GN
ChartStatus : Chart Not Prepared
Remark: CHART NOT DONE
Download RailOne for latest updates
Please call 139 for any assistance.''';

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}


Future<void> _pumpFor(WidgetTester tester, int ms) async {
  const int step = 50;
  for (int t = 0; t < ms; t += step) {
    await tester.pump(const Duration(milliseconds: step));
  }
}

Future<AppState> _seedTrip(
  WidgetTester tester,
  Store store, {
  required int dueAt,
  required int receivedAt,
  String externalId = 'trip',
}) async {
  await tester.runAsync(() async {
    await store.ingest(
      externalId: externalId,
      sender: 'VM-IRCTC',
      body: _irctcBody(dueAt),
      receivedAt: receivedAt,
      read: true,
      engine: engine,
    );
  });
  final AppState state = AppState(store: store, engine: engine);
  state.phase = AppPhase.ready;
  await tester.runAsync(() async {
    state.localCount = await store.messageCount();
    state.unreadCount = await store.unreadCount();
  });
  addTearDown(() => tester.runAsync(() async => state.dispose()));
  return state;
}

Widget _host(AppState state) => MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(
        skin: Skin.darkSkin,
        child: Scaffold(body: InboxScreen(state: state)),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  test('journeyGreetingLine names the train and readable route', () {
    expect(
      journeyGreetingLine(<String, Object?>{
        'title': 'IRCTC · PNR 1013097149',
        'train_name': 'UZHAVAN EXPRESS',
        'from_code': 'TJ',
        'to_code': 'MS',
      }),
      'UZHAVAN EXPRESS · Thanjavur → Chennai Egmore',
    );
    expect(
      journeyGreetingLine(<String, Object?>{
        'title': 'Redbus · PNR RB1234567',
        'from_code': 'BENGALURU',
        'to_code': 'CHENNAI',
      }),
      'Redbus · BENGALURU → CHENNAI',
    );
    expect(journeyGreetingLine(<String, Object?>{'title': 'Train'}), 'Train');
  });

  test('recentlyDepartedTravel returns only the last 48 hours, newest first', () async {
    final Store store = await freshStore();
    final int now = DateTime.utc(2026, 12, 31, 18).millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'past2h',
      sender: 'VM-IRCTC',
      body: _irctcBody(now - 2 * 3600000, pnr: '9000000001'),
      receivedAt: now - 86400000,
      engine: engine,
    );
    await store.ingest(
      externalId: 'past49h',
      sender: 'VM-IRCTC',
      body: _irctcBody(now - 49 * 3600000, pnr: '9000000002'),
      receivedAt: now - 3 * 86400000,
      engine: engine,
    );
    await store.ingest(
      externalId: 'future',
      sender: 'VM-IRCTC',
      body: _irctcBody(now + 2 * 3600000, pnr: '9000000003'),
      receivedAt: now - 3600000,
      engine: engine,
    );
    final List<Map<String, Object?>> departed =
        await store.recentlyDepartedTravel(nowMs: now);
    expect(departed, hasLength(1));
    expect((departed.single['due_at']! as num).toInt(), now - 2 * 3600000);

    // Hiding the source message hides its greeting too.
    await store.deleteMessage((departed.single['message_id']! as num).toInt());
    expect(await store.recentlyDepartedTravel(nowMs: now), isEmpty);
  });

  testWidgets('a departed journey greets the owner in the inbox', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Store store = (await tester.runAsync(freshStore))!;
    final AppState state = await _seedTrip(
      tester,
      store,
      dueAt: now - 2 * 3600000,
      receivedAt: now - 86400000,
    );
    await tester.pumpWidget(_host(state));
    await _settle(tester);
    await _pumpFor(tester, 900);

    expect(find.text('Hope you had a pleasant journey!'), findsOneWidget);
    expect(find.text('UZHAVAN EXPRESS · Thanjavur → Chennai Egmore'),
        findsOneWidget);
    expect(find.text('DEPARTS IN'), findsNothing);
    expect(find.byTooltip('Dismiss'), findsOneWidget);
  });

  testWidgets('dismissing the greeting hides it on a later app open', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Store store = (await tester.runAsync(freshStore))!;
    final AppState state = await _seedTrip(
      tester,
      store,
      dueAt: now - 2 * 3600000,
      receivedAt: now - 86400000,
    );
    await tester.pumpWidget(_host(state));
    await _settle(tester);
    await _pumpFor(tester, 900);
    expect(find.text('Hope you had a pleasant journey!'), findsOneWidget);

    await tester.tap(find.byTooltip('Dismiss'));
    await _settle(tester);
    await _pumpFor(tester, 300);
    expect(find.text('Hope you had a pleasant journey!'), findsNothing);

    final AppState reopened = AppState(store: store, engine: engine);
    reopened.phase = AppPhase.ready;
    addTearDown(() => tester.runAsync(() async => reopened.dispose()));
    await tester.pumpWidget(_host(reopened));
    await _settle(tester);
    await _pumpFor(tester, 900);
    expect(find.text('Hope you had a pleasant journey!'), findsNothing,
        reason: 'the dismissed greeting must not return on the next open');
  });

  testWidgets('a journey departed more than 48 hours ago gets no greeting', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Store store = (await tester.runAsync(freshStore))!;
    final AppState state = await _seedTrip(
      tester,
      store,
      dueAt: now - 49 * 3600000,
      receivedAt: now - 3 * 86400000,
    );
    await tester.pumpWidget(_host(state));
    await _settle(tester);
    await _pumpFor(tester, 900);
    expect(find.text('Hope you had a pleasant journey!'), findsNothing);
  });

  testWidgets('the greeting animates: tick first, then the message appears', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Store store = (await tester.runAsync(freshStore))!;
    final AppState state = await _seedTrip(
      tester,
      store,
      dueAt: now - 2 * 3600000,
      receivedAt: now - 86400000,
    );
    await tester.pumpWidget(_host(state));
    // Let the real database load finish, stopping on the exact frame the
    // greeting card first appears so its own animation starts from zero here.
    for (int i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 1));
      if (find.byTooltip('Dismiss').evaluate().isNotEmpty) break;
    }
    expect(find.text('Hope you had a pleasant journey!'), findsOneWidget);
    final Finder textOpacity = find
        .ancestor(
          of: find.text('Hope you had a pleasant journey!'),
          matching: find.byType(Opacity),
        )
        .first;
    expect(tester.widget<Opacity>(textOpacity).opacity, 0,
        reason: 'the tick mark draws first while the message is still hidden');

    // After the tick has drawn but before the text delay ends.
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<Opacity>(textOpacity).opacity, 0);

    // The message then slides and fades in.
    await tester.pump(const Duration(milliseconds: 160));
    final double mid = tester.widget<Opacity>(textOpacity).opacity;
    expect(mid, greaterThan(0));
    expect(mid, lessThan(1));
    await _pumpFor(tester, 900);
    expect(tester.widget<Opacity>(textOpacity).opacity, 1);
  });

  testWidgets('TravelRemainingTile fires onFinished once when the clock hits zero', (
    WidgetTester tester,
  ) async {
    int now = DateTime(2026, 12, 31, 20, 0).millisecondsSinceEpoch;
    final int due = now + 2000;
    int finished = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TravelRemainingTile(
          dueMs: due,
          skin: Skin.darkSkin,
          clock: () => now,
          onFinished: () => finished++,
        ),
      ),
    ));
    expect(find.text('00:00:02'), findsOneWidget);
    now += 2000;
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('00:00:00'), findsOneWidget);
    expect(finished, 1);
    now += 2000;
    await tester.pump(const Duration(seconds: 1));
    expect(finished, 1, reason: 'the completion callback must fire only once');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
