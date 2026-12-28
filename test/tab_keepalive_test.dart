/// Tabs stay alive after their first visit, so returning to Money or Tracker is
/// instant instead of remounting the screen and re-querying behind a spinner.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/money_screen.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';
import 'package:smsgrid/src/ui/shell.dart';

import 'render_screens.dart' as render;

Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<AppState> _seed() async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_tabs_');
  addTearDown(() => dir.delete(recursive: true));
  final Store store = await Store.open(path: '${dir.path}/tabs.db');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int now = DateTime.now().millisecondsSinceEpoch;
  await store.ingest(
    externalId: 'm1',
    sender: 'VM-HDFCBK',
    body: 'Rs 1,250.00 debited from A/c XX4321 at SWIGGY. Avl Bal INR 50,000.00.',
    receivedAt: now - 3600000,
    engine: engine,
  );
  await store.ingest(
    externalId: 'm2',
    sender: 'VM-IRCTCB',
    body: 'PNR 4512879032 Confirmed. Train 12627 KARNATAKA EXP, SBC to NDLS, '
        '15 Jan 2027 19:20, Coach S4 Seat 32 (Confirmed). Happy journey!',
    receivedAt: now - 7200000,
    engine: engine,
  );
  final AppState state = AppState(store: store, engine: engine);
  addTearDown(state.dispose);
  state.phase = AppPhase.ready;
  state.localCount = await store.messageCount();
  state.unreadCount = await store.unreadCount();
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('Money and Tracker stay alive after their first visit, with no spinner on return',
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = (await tester.runAsync(_seed))!;

    await tester.pumpWidget(render.wrap(AppShell(state: state), Skin.darkSkin));
    await _settle(tester);

    // First visit to Money loads it once.
    await tester.tap(find.text('Money').last);
    await _settle(tester);
    expect(find.byType(MoneyScreen), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'Money finished loading');

    // Go to Tracker: Money is kept alive offstage rather than disposed.
    await tester.tap(find.text('Tracker').last);
    await _settle(tester);
    expect(find.byType(RemindersScreen), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'Tracker finished loading');
    expect(find.byType(MoneyScreen, skipOffstage: false), findsOneWidget,
        reason: 'the Money tab must stay mounted so returning is instant');

    // A new import bumps dataVersion: the kept-alive Money tab reloads quietly,
    // keeping its figures on screen instead of showing a loading spinner.
    await tester.runAsync(() async {
      state.dataVersion++;
      await state.refreshCounts();
    });
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'silent refresh must not put a spinner over a loaded tab');
    await _settle(tester);

    // Return to Money: already built, still there, no spinner.
    await tester.tap(find.text('Money').last);
    await tester.pump();
    expect(find.byType(MoneyScreen), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: 'returning to a kept-alive tab must not reload from scratch');
  });
}
