/// Inbox layout rules: the journey ticket is a structured fact grid that
/// scrolls with the list, counters are digit-grouped, and the status tiles stay
/// compact. These cover the redesigned header/cards so they cannot regress to
/// run-on text or pinned slabs.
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
import 'package:smsgrid/src/ui/format.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';

String _dateIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${two(d.year % 100)}';
}

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<AppState> _seed(WidgetTester tester, {bool withJio = true}) async {
  final AppState state = (await tester.runAsync(() async {
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final Directory dir =
        await Directory.systemTemp.createTemp('inbox_layout_test_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/l.db');
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'irctc_compact',
      sender: 'JM-IRCTCI-S',
      body: 'PNR:5013063932,TRN:16866,DOJ:${_dateIn(1)},SL,TJ-MS,DP:21:50,'
          'Boarding at TJ only,\nSRI ARAVINDAN V,S4 1,\n'
          'Fare:345,C Fee:11.8+PG.This rail travel is insured.\n-IRCTC',
      receivedAt: now - 120000,
      read: false,
      engine: engine,
    );
    for (int i = 0; i < 20; i++) {
      // Alternate senders so consecutive rows do not fold into one group and
      // the list is long enough to scroll.
      await store.ingest(
        externalId: 'bank_$i',
        sender: i.isEven ? 'VM-HDFCBK' : 'VM-ICICIB',
        body: 'Rs ${100 + i}.00 debited from A/c XX4321 at CAFE. '
            'Avl Bal INR 9,500.',
        receivedAt: now - 300000 - i * 60000,
        read: true,
        engine: engine,
      );
    }
    if (withJio) {
      await store.ingest(
        externalId: 'jio_50',
        sender: 'JT-JioPay-S',
        body: 'Data usage Alert!\n50% of your daily data used as of '
            '03-Jun-26 15:10\nJio Number: 8610097064\nDaily Quota: 2.50 GB',
        receivedAt: now - 60000,
        read: true,
        engine: engine,
      );
    }
    final AppState s = AppState(store: store, engine: engine);
    s.phase = AppPhase.ready;
    s.localCount = await store.messageCount();
    s.unreadCount = await store.unreadCount();
    return s;
  }))!;
  addTearDown(() => tester.runAsync(() async => state.dispose()));
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('countLabel groups counts the way Indian readers expect', () {
    expect(countLabel(0), '0');
    expect(countLabel(999), '999');
    expect(countLabel(4682), '4,682');
    expect(countLabel(12574), '12,574');
    expect(countLabel(123456), '1,23,456');
  });

  testWidgets('journey ticket is a fact grid with time, route and labels',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    // Header, route, time and fact tiles are separate structured pieces.
    expect(find.text('UPCOMING JOURNEY'), findsOneWidget);
    expect(find.text('9:50 PM'), findsOneWidget);
    expect(find.text('TOMORROW'), findsOneWidget);
    expect(find.text('Thanjavur → Chennai Egmore'), findsOneWidget);
    expect(find.text('CLASS'), findsOneWidget);
    expect(find.text('SL'), findsOneWidget);
    expect(find.text('COACH'), findsOneWidget);
    expect(find.text('S4'), findsOneWidget);
    expect(find.text('SEAT'), findsOneWidget);
    expect(find.text('BOARDING'), findsOneWidget);
    expect(find.text('TRAIN'), findsOneWidget);
    expect(find.text('16866'), findsOneWidget);
    // No run-on dot-separated paragraph is left behind.
    expect(find.textContaining('Class SL ·'), findsNothing);
    expect(find.textContaining('· Coach'), findsNothing);

    // The Jio strip stacks its headline above the detail instead of squeezing
    // them onto one line, and still keeps its exact readings.
    expect(find.text('JIO DAILY DATA'), findsOneWidget);
    expect(find.text('50% used'), findsOneWidget);
    expect(find.text('2.5 GB / day'), findsOneWidget);
    expect(find.text('1.25 GB used · 1.25 GB left of 2.5 GB'), findsOneWidget);
  });

  testWidgets('journey ticket scrolls away with the list, not pinned on top',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withJio: false);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    expect(find.text('View SMS').hitTestable(), findsOneWidget);
    final Finder verticalList = find.byWidgetPredicate(
      (Widget w) => w is ListView && w.scrollDirection == Axis.vertical,
    );
    expect(verticalList, findsOneWidget);
    await tester.drag(verticalList, const Offset(0, -520));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('View SMS').hitTestable(), findsNothing,
        reason: 'the journey card belongs to the list scroll, not the header');
    expect(find.text('BOARDING').hitTestable(), findsNothing);
  });

  testWidgets('header caption carries the grouped total and unread figure; no counter banner',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withJio: false);
    state.unreadCount = 4682;
    state.localCount = 12574;

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    // 21 rows are seeded (1 ticket + 20 bank alerts); the caption puts the
    // grouped total with the unread count beside it.
    expect(find.text('21 messages · 4,682 unread'), findsOneWidget);

    // The old two-tile counter banner ("unread" / "on device" cards) is gone.
    expect(find.text('on device'), findsNothing);
    expect(find.text('unread'), findsNothing);
  });

  testWidgets('caption drops the unread suffix when nothing is unread',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withJio: false);
    state.unreadCount = 0;

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    expect(find.text('21 messages'), findsOneWidget);
    expect(find.textContaining('unread'), findsNothing);
  });
}
