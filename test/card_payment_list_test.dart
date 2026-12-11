/// The drill-down header, drawn: a capped list must not state a subset as the total.
///
/// QA round four found the sentence two taps behind the tile: 450 payments read
/// "400 entries · ₹2,00,000 total" under a "₹2,25,000" tile, because the header
/// summed the rows it had rendered. Reading the header string here — from the widget
/// tree, not from a variable the screen already computed — is the point: an
/// assertion on the same number the screen asks for would pass with the bug restored.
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
import 'package:smsgrid/src/ui/money_detail_screen.dart';

import 'render_screens.dart' as render;

List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

Future<AppState> storeWith450Payments() async {
  final String dir = Directory.systemTemp.createTempSync('w9_list').path;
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
  for (int i = 0; i < 450; i++) {
    await store.ingest(
      externalId: 'p$i',
      sender: 'VM-ICICIB',
      // Every message prints its own balance, counting down ₹500 at a time: a real
      // payment history, and one that the fold cannot mistake for a repeat.
      body: 'Rs 500.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
          'Avl Bal INR ${500000 - 500 * i}.',
      receivedAt: now - (450 - i) * 3600000,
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

  testWidgets('450 payments: the header states the tile total and admits it is paged',
      (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(storeWith450Payments))!;
    final ({int count, double total}) totals = (await tester.runAsync(
      () => state.store.movementTotals('card_payment'),
    ))!;

    await tester.pumpWidget(
      render.wrap(
        MoneyDetailScreen(
          state: state,
          title: 'Paid to cards',
          caption: 'Card bill payments are money out, but not spending.',
          loader: () => state.store.transactionsOfKind('card_payment'),
          totals: () => state.store.movementTotals('card_payment'),
        ),
        Skin.darkSkin,
      ),
    );

    for (int i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }

    final List<String> text = drawnText(tester);
    expect(totals.count, 450);
    expect(totals.total, 225000.0);

    // The total on screen is the window's, not the page's. ₹2,25,000 formats as
    // "₹2,25,000" through `money`, so assert on that exact string rather than on the
    // number the screen computed.
    expect(
      text.any((String s) => s.contains('₹2,25,000')),
      isTrue,
      reason: 'the header must state the tile total, not the 400 rendered rows: $text',
    );
    expect(
      text.any((String s) => s.contains('₹2,00,000')),
      isFalse,
      reason: 'the truncated page total is exactly the lie QA measured: $text',
    );
    expect(
      text.any((String s) => s.contains('450')),
      isTrue,
      reason: 'and it says how many entries the window really holds: $text',
    );
    expect(
      text.any((String s) => s.contains('showing the newest 400')),
      isTrue,
      reason: 'a capped list has to say it is capped, plainly: $text',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
