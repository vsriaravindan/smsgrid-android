/// The card list's headline rule: a settled, past-grace bill is not a debt.
///
/// These are the pure decisions behind `CardsScreen`, tested without a widget
/// tree because they are the part that was wrong: a card that had rolled into a
/// new cycle kept showing last month's paid bill as its figure.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/format.dart' show kHiddenMoney;

/// A cycle row shaped like one `Store.cardCycles()` returns.
Map<String, Object?> _card({
  double? due = 60000,
  double paid = 0,
  int? dueAt,
  String? cycle = '2026-06',
  int? cycleDay = 5,
  String? label = 'Amazon Pay',
  String? last4 = '5005',
}) {
  final double left = due == null ? 0 : due - paid;
  return <String, Object?>{
    'id': 1,
    'issuer': 'icici',
    'last4': last4,
    'label': label,
    'cycle_day': cycleDay,
    'cycle_key': cycle,
    'due_amount': due,
    'minimum_due': due == null ? null : 1200.0,
    'due_at': dueAt,
    'paid': paid,
    'outstanding': left < 0 ? 0.0 : left,
  };
}

void main() {
  final int now = DateTime(2026, 6, 15, 10).millisecondsSinceEpoch;
  int daysFromNow(int days) =>
      DateTime(2026, 6, 15 + days, 12).millisecondsSinceEpoch;

  group('card headline', () {
    test('a settled bill past its grace becomes the next cycle', () {
      final Map<String, Object?> row = _card(
        paid: 60000,
        dueAt: daysFromNow(-11),
      );

      expect(isSettledRow(row), isTrue);
      expect(cardAwaitsNextCycle(row, now), isTrue);
      expect(cardHeadline(row, now), 'New cycle — statement awaited');
    });

    test('an outstanding bill still leads with its amount', () {
      final Map<String, Object?> row = _card(dueAt: daysFromNow(3));

      expect(isSettledRow(row), isFalse);
      expect(cardAwaitsNextCycle(row, now), isFalse);
      expect(cardHeadline(row, now), '₹60,000 due');
    });

    test('a settled bill inside the grace window is still this cycle', () {
      final Map<String, Object?> row = _card(
        paid: 60000,
        dueAt: daysFromNow(2),
      );

      expect(isSettledRow(row), isTrue);
      expect(cardAwaitsNextCycle(row, now), isFalse);
      expect(cardHeadline(row, now), 'Bill settled');
    });

    test('a card with no statement says so instead of showing zero', () {
      final Map<String, Object?> row = _card(due: null, cycle: null);

      expect(cardHasBill(row), isFalse);
      expect(isSettledRow(row), isFalse);
      expect(cardAwaitsNextCycle(row, now), isFalse);
      expect(cardHeadline(row, now), 'No bill yet');
    });

    test('a card owing money with no due date is still due', () {
      final Map<String, Object?> row = _card(dueAt: null);

      expect(cardAwaitsNextCycle(row, now), isFalse);
      expect(cardHeadline(row, now), '₹60,000 due');
    });

    test('masking hides the figure but keeps the word due', () {
      final Map<String, Object?> row = _card(dueAt: daysFromNow(3));

      expect(cardHeadline(row, now, hidden: true), '$kHiddenMoney due');
    });
  });

  group('due label', () {
    test('due in three days reads in 3 days', () {
      expect(dueLabel(daysFromNow(3), now), 'in 3 days');
    });

    test('a bill due later today reads due today', () {
      expect(dueLabel(daysFromNow(0), now), 'due today');
    });

    test('a bill due tomorrow reads due tomorrow', () {
      expect(dueLabel(daysFromNow(1), now), 'due tomorrow');
    });

    test('a bill five days past reads 5 days ago', () {
      expect(dueLabel(daysFromNow(-5), now), '5 days ago');
    });

    test('no due date says so rather than inventing one', () {
      expect(dueLabel(null, now), 'no due date');
    });
  });

  group('card identity', () {
    test('issuer, tail and product are joined the way the app speaks', () {
      expect(cardName(_card()), 'ICICI · 5005 · Amazon Pay');
    });

    test('a product label that only repeats the issuer is dropped', () {
      expect(cardName(_card(label: 'ICICI')), 'ICICI · 5005');
    });

    test('history cycle keys read as months', () {
      expect(cycleLabel('2026-06'), 'Jun 2026');
      expect(cycleLabel(null), 'statement');
    });
  });
}
