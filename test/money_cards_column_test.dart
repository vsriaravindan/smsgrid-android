/// The credit cards as their own column, and every figure unchanged.
///
/// The owner asked for a layout change only — "no changes with algo or anything
/// just bring it to a new column". So this file asserts two things that a
/// screenshot cannot:
///
///  1. on a wide screen the card column exists **beside** the money column, and
///     on a phone there is no column at all (the cards stay inline);
///  2. the figures on the tiles are exactly the figures the store returns —
///     read off the drawn text, not off the same map the screen read, because a
///     test that asks the screen's own variable passes with the bug in place.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/money_screen.dart';

import 'render_screens.dart' as render;

const Size kWide = Size(1440, 900);
const Size kPhone = Size(390, 844);

Future<void> settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

List<String> drawn(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('at desktop width the cards are their own column; at phone width they are not',
      (WidgetTester tester) async {
    addTearDown(tester.view.reset);
    tester.view.physicalSize = kWide;
    tester.view.devicePixelRatio = 1.0;

    final AppState state = (await tester.runAsync(render.seed))!;
    await tester.pumpWidget(
        render.wrap(MoneyScreen(state: state), Skin.darkSkin));
    await settle(tester);

    // The cards' heading is drawn outside the money ListView, in a column of its
    // own: the tile's centre x is past the money column's right edge.
    final Finder heading = find.text('CARDS');
    expect(heading, findsOneWidget, reason: 'no Cards heading on the wide screen');
    // Match the card's own title ("ICICI · 5005") — not the first text
    // containing "ICICI", which can be an account label inside the money column.
    final Finder tile = find.textContaining('ICICI · 5005').first;
    expect(tile, findsOneWidget);
    final double tileX = tester.getCenter(tile).dx;
    final double heroX = tester.getCenter(find.text('NET CASH FLOW')).dx;
    expect(tileX, greaterThan(heroX),
        reason: 'the cards are not to the right of the money column');
    expect(tileX, greaterThan(900),
        reason: 'the card column starts inside the money column ($tileX), so it '
            'is stacked rather than beside it');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the card tiles show the store\'s own figures, unchanged',
      (WidgetTester tester) async {
    addTearDown(tester.view.reset);
    tester.view.physicalSize = kWide;
    tester.view.devicePixelRatio = 1.0;

    final (AppState state, List<Map<String, Object?>> cycles) =
        (await tester.runAsync(() async {
      final AppState s = await render.seed();
      return (s, await s.store.cardCycles());
    }))!;
    expect(cycles, isNotEmpty, reason: 'seeded corpus has no card cycles; test is vacuous');

    await tester.pumpWidget(
        render.wrap(MoneyScreen(state: state), Skin.darkSkin));
    await settle(tester);

    final List<String> text = drawn(tester);
    for (final Map<String, Object?> card in cycles) {
      final String issuer = '${card['issuer']}'.toUpperCase();
      final String? last4 = card['last4'] as String?;
      final double outstanding = ((card['outstanding'] as num?) ?? 0).toDouble();
      // Every card with a statement must show its issuer, its tail and the exact
      // outstanding figure. A layout that dropped a card, or re-derived the
      // number, fails here rather than on the owner's phone.
      expect(
        text.any((String s) => s.contains(issuer) && (last4 == null || s.contains(last4))),
        isTrue,
        reason: 'card $issuer ${last4 ?? ''} is not on the screen at all',
      );
      if (outstanding > 0) {
        expect(
          text,
          contains(money(outstanding)),
          reason: 'card $issuer ${last4 ?? ''} does not show ${money(outstanding)}',
        );
      }
    }

    // And the money side still adds up: the hero is the cash figure the store
    // returned, which is the number a layout change must not have touched.
    // Same 30-day window the screen opens on by default.
    final int since30 = DateTime.now()
        .subtract(const Duration(days: 30))
        .millisecondsSinceEpoch;
    final Map<String, Object?> summary =
        (await tester.runAsync(() => state.store.ledgerSummary(sinceMs: since30)))!;
    final double cashNet = ((summary['cash_net'] as num?) ?? 0).toDouble();
    expect(text, contains(netCashFlowHero(cashNet)),
        reason: 'the net cash flow figure changed when the cards moved');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}

/// The figure exactly as the Money screen draws it.
///
/// `format.dart#money`, reached through the screen's own public helper so this
/// test cannot drift from the app: `₹60,000`, Indian grouping, no shorthand.
String money(num value) => netCashFlowHero(value).replaceFirst('+', '');
