/// The merchant drill-down opened from "Top merchants" must state the merchant's
/// real total, not the total of the 200 rows its capped list happened to draw.
///
/// The card-payment list was fixed by handing `MoneyDetailScreen` a `totals:`
/// callback; three other call sites kept the old behaviour and kept lying the same
/// way. This test drives the *wiring*, not the screen: it pumps the real
/// `MoneyScreen`, taps the real merchant row, and reads the sentence the pushed
/// screen draws. Delete the `totals:` line in `_openMerchant` and this test fails on
/// "₹20,000" — the newest 200 rows at ₹100 — which is exactly the number the owner
/// used to see under a ₹30,000 tile.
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

import 'render_screens.dart' as render;

/// Pump until [done] is true, or fail after [rounds].
///
/// A fixed budget of `runAsync(delay(25ms))` is enough on an idle machine and not
/// enough when the full suite is running five files at once: the pushed screen's
/// own queries had not returned yet, the header still read its caption, and the
/// test failed on the clock rather than on the code. This polls the real event loop
/// and gives a load-slow test 30 rounds (~3s) instead of 8.
Future<void> pumpUntil(
  WidgetTester tester,
  bool Function() done, {
  int rounds = 30,
}) async {
  for (int i = 0; i < rounds; i++) {
    if (done()) {
      await tester.pump(const Duration(milliseconds: 20));
      return;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 60)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
  await tester.pump(const Duration(milliseconds: 20));
}

List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

/// 300 payments to Swiggy and 25 to Zomato, all inside the screen's default
/// 30-day window.
///
/// The second merchant is not decoration: with only Swiggy rows, a merchant filter
/// that did nothing would still total 300 and the test would pass against a broken
/// aggregate. 25 extra rows make "no filter" read 325 / ₹54,975, a shape this test
/// can catch. Every message prints its own declining balance so no two can fold.
Future<AppState> storeWithMerchants() async {
  final String dir = Directory.systemTemp.createTempSync('w9_merchant').path;
  final Store store = await Store.open(path: '$dir/db.sqlite');
  addTearDown(() async {
    await store.close();
    try {
      Directory(dir).deleteSync(recursive: true);
    } catch (_) {}
  });
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int now = DateTime.now().millisecondsSinceEpoch;
  // Spread over 20 days, hourly, newest last — comfortably inside 30 days.
  for (int i = 0; i < 300; i++) {
    await store.ingest(
      externalId: 'swiggy$i',
      sender: 'VM-ICICIB',
      body: 'Rs 100.00 debited from A/c XX4321 at SWIGGY. '
          'Avl Bal INR ${900000 - 100 * i}.',
      receivedAt: now - (300 - i) * 3600000,
      engine: engine,
    );
  }
  for (int i = 0; i < 25; i++) {
    await store.ingest(
      externalId: 'zomato$i',
      sender: 'VM-ICICIB',
      body: 'Rs 999.00 debited from A/c XX4321 at ZOMATO. '
          'Avl Bal INR ${800000 - 999 * i}.',
      receivedAt: now - (400 - i) * 3600000,
      engine: engine,
    );
  }
  return AppState(store: store, engine: engine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('tapping Swiggy on Money opens a header with its real total, paged',
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(storeWithMerchants))!;
    // The aggregate the screen is supposed to ask for. Asserting it separately keeps
    // the expectations below honest even if the store itself changes.
    final ({int count, double total}) aggregate = (await tester.runAsync(
      () => state.store.filteredTotals(merchant: 'Swiggy'),
    ))!;
    expect(aggregate.count, 300);
    expect(aggregate.total, 30000.0);

    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => MoneyScreen(state: state)),
        Skin.darkSkin,
      ),
    );

    // Real I/O does not complete inside the fake-async zone: hand control back to
    // the event loop, then pump. Never pumpAndSettle — the spend chart animates
    // forever and the suite would hang instead of failing.
    // Wait for the screen's own data before driving it: the merchant row only exists
    // once `_load` has returned.
    await pumpUntil(tester, () => find.text('Top merchants').evaluate().isNotEmpty);

    // The merchant list sits below the hero, chart and category bars, so scroll to
    // it. Widget order is the builder order: "Top merchants" is drawn before
    // "Movements", so the first `Swiggy` Text in the tree is the merchant row.
    final Finder list = find.byType(ListView).first;
    for (int i = 0; i < 15 && find.text('Swiggy').evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -260));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(find.text('Swiggy'), findsWidgets,
        reason: 'the merchant row has to be reachable to tap it: ${drawnText(tester)}');

    final Element row = find.text('Swiggy').first.evaluate().single;
    await tester.tapAt(tester.getCenter(find.byWidget(row.widget)));
    await tester.pump();

    // Let the route transition finish, then wait for the pushed screen's own
    // queries — the header only states a real total once `_totals` has come back.
    await tester.pump(const Duration(milliseconds: 400));
    await pumpUntil(
      tester,
      () => drawnText(tester).any((String s) => s.contains('total across')),
    );

    final List<String> text = drawnText(tester);
    final String joined = text.join('\n');

    expect(
      joined.contains('₹30,000 total across 300 entries · showing the newest 200'),
      isTrue,
      reason: 'the header must state the whole window and admit the list is paged: $text',
    );
    expect(
      joined.contains('₹20,000'),
      isFalse,
      reason: 'the newest 200 rows at ₹100 is exactly the subset the old header '
          'described as the total: $text',
    );
    expect(
      joined.contains('₹54,975'),
      isFalse,
      reason: "and Zomato's 25 rows are not Swiggy's total: $text",
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets("tapping a category on Money states that category's real total",
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(storeWithMerchants))!;
    final ({int count, double total}) aggregate = (await tester.runAsync(
      () => state.store.filteredTotals(category: 'food'),
    ))!;
    // Both merchants classify as food: 300 x ₹100 + 25 x ₹999. If this is not the
    // shape, the classifier changed and the expectations below need rethinking, not
    // weakening.
    expect(aggregate.count, 325);
    expect(aggregate.total, 54975.0);

    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => MoneyScreen(state: state)),
        Skin.darkSkin,
      ),
    );
    await pumpUntil(tester, () => find.text('Where it went').evaluate().isNotEmpty);

    final Finder list = find.byType(ListView).first;
    for (int i = 0; i < 15 && find.text('Food').evaluate().isEmpty; i++) {
      await tester.drag(list, const Offset(0, -260));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(find.text('Food'), findsWidgets,
        reason: 'the category row has to be reachable: ${drawnText(tester)}');
    await tester.tapAt(tester.getCenter(find.text('Food').first));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await pumpUntil(
      tester,
      () => drawnText(tester).any((String s) => s.contains('total across')),
    );

    final String joined = drawnText(tester).join('\n');
    expect(
      joined.contains('₹54,975 total across 325 entries · showing the newest 200'),
      isTrue,
      reason: 'the category header must read the window, not the page: $joined',
    );
    expect(joined.contains('₹20,000'), isFalse,
        reason: 'the newest 200 rows at ₹100 is the subset the bug reported: $joined');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
