/// What the Money hero says, and what the spend chart is fed.
///
/// Two owner-reported bugs, both in `lib/src/ui/money_screen.dart`:
///
///  * the hero printed `_summary['net']` — credit minus *card spending*, which
///    never sees a card bill payment, a loan instalment or an ATM withdrawal —
///    under a label that read `SPENT`;
///  * `_dailySeries` re-floored a **local** midnight to a **UTC** multiple, while
///    `spendByDay()` now keys on local midnight, so on a +05:30 phone no bar
///    matched a row and the chart drew zeroes.
///
/// No `pumpAndSettle` anywhere in this file: the screen carries a chart and an
/// animation that never settle, and a previous attempt at exactly this test hung
/// the suite for four minutes waiting for them.
library;

// ignore_for_file: deprecated_member_use
// Same suppression as money_screen.dart itself: material.dart is deprecated in
// favour of a successor package newer than this app's dependency floor.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/format.dart';
import 'package:smsgrid/src/ui/money_screen.dart';

import 'render_screens.dart' as render;

/// Every string the screen actually draws.
///
/// Reading the widget tree instead of a variable is the point: a test that asks
/// the same `_summary` map the screen asks would pass with the bug still there.
List<String> drawnText(WidgetTester tester) => tester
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

  // ---------------------------------------------------------------------
  // The screen itself
  // ---------------------------------------------------------------------

  testWidgets('Money leads with what you have, then what you spent', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(render.seed))!;
    final int since30 = DateTime.now()
        .subtract(const Duration(days: 30))
        .millisecondsSinceEpoch;
    final Map<String, Object?> summary = (await tester.runAsync(
      () => state.store.ledgerSummary(sinceMs: since30),
    ))!;
    final List<Map<String, Object?>> accounts =
        (await tester.runAsync(() => state.store.latestBalances()))!;
    final double totalBalance = accounts.fold<double>(
      0,
      (double sum, Map<String, Object?> r) =>
          sum + ((r['balance'] as num?) ?? 0).toDouble(),
    );

    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => MoneyScreen(state: state)),
        Skin.darkSkin,
      ),
    );
    for (int i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 80));
    }

    final List<String> text = drawnText(tester);

    // 1. What you have leads: the calm accounts total, exact rupees.
    expect(text, contains('IN YOUR ACCOUNTS'));
    expect(text, contains(money(totalBalance)),
        reason: 'the accounts total is missing or uses shorthand');
    // 2. What you spent is next, as a neutral positive figure.
    expect(text, contains('SPENDING'));
    expect(text, contains('SPENT'));
    final double debit = ((summary['debit'] as num?) ?? 0).toDouble();
    expect(text, contains(money(debit)),
        reason: 'the spending figure is not money(debit)');
    // 3. The old huge negative NET CASH FLOW hero no longer sits above both.
    expect(text.where((String s) => s.trim() == 'NET CASH FLOW'), isEmpty,
        reason: 'the scary cash-flow hero is still the page headline');
    expect(text.where((String s) => s.contains('money in minus money that left')), isEmpty);

    // Tear down so the chart's ticker is disposed with the tree.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  // ---------------------------------------------------------------------
  // The chart series (pure), which is where the zone bug lived
  // ---------------------------------------------------------------------

  group('dailySpendSeries', () {
    test('a spend today lands in today\'s bar, not in a UTC-shifted one', () {
      // 09:20 local today. The old code floored this to a UTC midnight, which
      // east of UTC is 5h30m earlier than the local midnight `spendByDay`
      // returns — a 19,800,000 ms miss on +05:30.
      final DateTime now = DateTime.now();
      final int nowMs = DateTime(
        now.year,
        now.month,
        now.day,
        9,
        20,
      ).millisecondsSinceEpoch;
      final int localMidnight = DateTime(
        now.year,
        now.month,
        now.day,
      ).millisecondsSinceEpoch;
      final int utcFloored = localMidnight ~/ 86400000 * 86400000;

      final List<double> series = dailySpendSeries(
        <Map<String, Object?>>[
          <String, Object?>{'day': localMidnight, 'amount': 4200.0, 'count': 1},
        ],
        span: 30,
        nowMs: nowMs,
      );

      expect(series.length, 30);
      expect(
        series.last,
        4200.0,
        reason:
            'today\'s bar is empty — the lookup key missed the local-day row',
      );
      expect(series.fold<double>(0, (double a, double b) => a + b), 4200.0);

      // On a phone east of UTC the re-floor really did miss: assert the two keys
      // differ here, so this test is not vacuous west of Greenwich or on a UTC
      // build machine.
      if (DateTime.now().timeZoneOffset != Duration.zero) {
        expect(
          utcFloored,
          isNot(localMidnight),
          reason:
              'the UTC floor equals the local midnight in this zone, '
              'so this test cannot catch a regression on this machine',
        );
      }
    });

    test('quiet days stay as zeroes, in order, oldest first', () {
      final DateTime now = DateTime.now();
      final int nowMs = DateTime(
        now.year,
        now.month,
        now.day,
        12,
      ).millisecondsSinceEpoch;
      int day(int back) =>
          DateTime(now.year, now.month, now.day - back).millisecondsSinceEpoch;

      final List<double> series = dailySpendSeries(
        <Map<String, Object?>>[
          <String, Object?>{'day': day(2), 'amount': 100.0, 'count': 1},
          <String, Object?>{'day': day(0), 'amount': 50.0, 'count': 2},
        ],
        span: 3,
        nowMs: nowMs,
      );
      expect(series, <double>[100.0, 0.0, 50.0]);
    });

    test('_dailySeries no longer floors the key to a UTC multiple', () {
      // A source check, because the arithmetic above is right only as long as
      // nobody puts the floor back. Cheap, and it fails loudly with the reason.
      // Comments are stripped first: the fix's own `///` note names the broken
      // expression, and matching prose is not the bug.
      final String source = File('lib/src/ui/money_screen.dart')
          .readAsLinesSync()
          .where((String line) => !line.trimLeft().startsWith('//'))
          .join('\n');
      expect(
        source.contains('~/ dayMs * dayMs'),
        isFalse,
        reason:
            'the UTC re-floor is back in money_screen.dart; on +05:30 it '
            'blanks the spend chart because spendByDay keys on local midnight',
      );
      expect(source.contains('dailySpendSeries'), isTrue);
    });
  });
}
