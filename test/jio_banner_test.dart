/// The Jio data strip in the inbox: bar at the percentage the SMS states,
/// quota from the SMS, history on tap, and no trace of the removed smart order.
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
import 'package:smsgrid/src/ui/inbox_screen.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('the Jio strip shows the 50% reading and opens daily history', (
    WidgetTester tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('jio_banner');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/j.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;

      await store.ingest(
        externalId: 'jio_50',
        sender: 'JT-JioPay-S',
        body: 'Data usage Alert!\n'
            '50% of your daily data used as of 03-Jun-26 15:10\n'
            'Jio Number: 8610097064\n'
            'Daily Quota: 2.50 GB\n'
            'For data saving tips: http://tiny.jio.com/Savingasm',
        receivedAt: now - 60000,
        engine: engine,
      );
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
      ),
    );
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(find.text('JIO DAILY DATA'), findsOneWidget);
    expect(find.text('50% used'), findsOneWidget);
    expect(find.text('2.5 GB / day'), findsOneWidget);
    expect(
      find.text('1.25 GB used · 1.25 GB left of 2.5 GB'),
      findsOneWidget,
    );
    final LinearProgressIndicator bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator).first,
    );
    expect(bar.value, closeTo(0.5, 0.0001),
        reason: 'the bar must sit at the 50% the Jio SMS reported');

    // The smart order is gone: no sort toggle, no tier headers.
    expect(find.byTooltip('Search'), findsOneWidget);
    expect(find.byIcon(Icons.auto_awesome_rounded), findsNothing);
    expect(
      find.byWidgetPredicate((Widget w) =>
          w is Tooltip && (w.message ?? '').toLowerCase().contains('smart')),
      findsNothing,
    );

    await tester.tap(find.text('50% used'));
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('Jio daily data'), findsOneWidget);
    expect(find.text('Recent days'), findsOneWidget);
    expect(find.text('Today'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the Jio strip is part of the inbox list and scrolls out of view', (
    WidgetTester tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('jio_scroll');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/j.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;
      await store.ingest(
        externalId: 'jio_50',
        sender: 'JT-JioPay-S',
        body: 'Data usage Alert!\n50% of your daily data used as of 03-Jun-26 15:10\n'
            'Jio Number: 8610097064\nDaily Quota: 2.50 GB',
        receivedAt: now - 60000,
        engine: engine,
      );
      for (int i = 0; i < 24; i++) {
        await store.ingest(
          externalId: 'bank_$i',
          // Distinct senders so the rows stay one per message instead of
          // collapsing into one grouped run; the test needs enough height to
          // actually scroll the Jio strip off screen.
          sender: '+9198765${(10000 + i)}',
          body: 'Rs ${100 + i}.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
          receivedAt: now - 120000 - i * 60000,
          engine: engine,
        );
      }
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
      ),
    );
    for (int i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(find.text('JIO DAILY DATA'), findsOneWidget);
    final Finder verticalList = find.byWidgetPredicate(
      (Widget w) => w is ListView && w.scrollDirection == Axis.vertical,
    );
    expect(verticalList, findsOneWidget);
    await tester.drag(verticalList, const Offset(0, -1200));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.text('JIO DAILY DATA').hitTestable(), findsNothing,
        reason: 'the Jio strip must scroll with the inbox, not stay pinned on top');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the Jio banner setting hides the strip and persists', (
    WidgetTester tester,
  ) async {
    late AppState state;
    late Store store;
    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('jio_toggle');
      addTearDown(() => dir.delete(recursive: true));
      store = await Store.open(path: '${dir.path}/j.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;
      await store.ingest(
        externalId: 'jio_50',
        sender: 'JT-JioPay-S',
        body: 'Data usage Alert!\n50% of your daily data used as of 03-Jun-26 15:10\n'
            'Jio Number: 8610097064\nDaily Quota: 2.50 GB',
        receivedAt: now - 60000,
        engine: engine,
      );
      state = AppState(store: store, engine: engine);
      expect(state.jioBannerEnabled, isTrue);
      await state.setJioBannerEnabled(false);
    });

    expect(await tester.runAsync(() => store.getSetting(kJioBannerKey)), 'false');

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
      ),
    );
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.text('JIO DAILY DATA'), findsNothing,
        reason: 'the setting must hide the Jio strip');
    expect(find.text('No alert today'), findsNothing);

    await tester.runAsync(() => state.setJioBannerEnabled(true));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('JIO DAILY DATA'), findsOneWidget,
        reason: 'turning it back on shows the strip again without a reload');
    expect(await tester.runAsync(() => store.getSetting(kJioBannerKey)), 'true');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
