/// The four money scenarios, with the arithmetic written out so nobody has to
/// trust a number in a brief again.
///
/// Two numbers in the brief that started this work were wrong in opposite
/// directions, and both cost a round trip. It stated −20,050 for the mixed month
/// below, whose movements give 32,750 — a reviewer was right to refuse it. Then the
/// "correction" claimed −20,450 for QA's month, whose movements give −20,050; that
/// correction double-counted the 1,200 in. Every expectation here is a sum, not a
/// bare literal, so an edit has to face the arithmetic.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  Future<double> cashNetOf(List<String> bodies) async {
    final Store s = await Store.open(path: inMemoryDatabasePath);
    addTearDown(s.close);
    final int base = DateTime.now().millisecondsSinceEpoch - 30 * 86400000;
    int i = 0;
    for (final String b in bodies) {
      await s.ingest(
        externalId: 'fin_$i',
        sender: 'VM-ICICIB',
        body: b,
        receivedAt: base + (i + 1) * 86400000,
        engine: engine,
      );
      i++;
    }
    final Map<String, Object?> sum = await s.ledgerSummary();
    return (sum['cash_net'] as num).toDouble();
  }

  test('a normal month is income minus what actually left the bank', () async {
    // 50,000 in; 6,000 paid to the card and 2,000 from an ATM out. The 6,000 card
    // purchase moves no bank money until the bill is paid, which is what it was.
    final double got = await cashNetOf(<String>[
      'Rs 6,000.00 spent on your ICICI Bank Credit Card XX5005 at FLIPKART. '
          'Avl Limit: INR 94,000.',
      'Rs 6,000.00 debited from A/c XX4321 towards credit card payment. '
          'Avl Bal INR 44,000.',
      'Rs 2,000.00 withdrawn from ATM using A/c XX4321. Avl Bal INR 42,000.',
      'Rs 50,000.00 credited to account XX4321 by NEFT. Avl Bal INR 92,000.',
    ]);
    expect(got, 50000.0 - 6000.0 - 2000.0, reason: '42,000');
  });

  test('a small purchase settled by a big payment is just the payment', () async {
    final double got = await cashNetOf(<String>[
      'Rs 100.00 spent on your ICICI Bank Credit Card XX5005 at CAFE. '
          'Avl Limit: INR 99,900.',
      'Rs 6,000.00 debited from A/c XX4321 towards credit card bill payment. '
          'Avl Bal INR 44,000.',
    ]);
    expect(got, -6000.0);
  });

  test('a mixed month: the card spend counts when the bill is paid, not before',
      () async {
    // The corrected scenario. The movements QA tested were 2,000 out at an ATM,
    // 9,250 out at a merchant, 6,000 paid to the card, 50,000 in, and a 3,200 card
    // purchase. The card purchase moves no bank money, so it is not in the sum:
    //   50,000 - (2,000 + 9,250 + 6,000) = 32,750
    // The brief said -20,050 for this set, which matches no reading of it; -20,050
    // belongs to the *other* QA month (cashback 1,200 in, 10,000 card bill out). Both
    // numbers were wrong once, in opposite directions, so both are written as sums.
    const double income = 50000;
    const double atm = 2000;
    const double merchant = 9250;
    const double cardBillPaid = 6000;
    final double got = await cashNetOf(<String>[
      'Rs 2,000.00 withdrawn from ATM using A/c XX4321. Avl Bal INR 42,000.',
      'Rs 9,250.00 debited from A/c XX4321 at CROMA. Avl Bal INR 32,750.',
      'Rs 6,000.00 debited from A/c XX4321 towards credit card payment. '
          'Avl Bal INR 26,750.',
      'Rs 50,000.00 credited to account XX4321 by NEFT. Avl Bal INR 76,750.',
      'Rs 3,200.00 spent on your ICICI Bank Credit Card XX5005 at MYNTRA. '
          'Avl Limit: INR 96,800.',
    ]);
    expect(got, income - atm - merchant - cardBillPaid, reason: '32,750');
  });

  test('a card bill announced twice on one day is one payment', () async {
    // The two sides of one payment - the bank reporting the debit and the card
    // confirming receipt - fold into one `card_payments` row, so the passbook shows
    // one payment. This is the same-day case `store_test.dart` pins from the other
    // direction.
    final Store s = await Store.open(path: inMemoryDatabasePath);
    addTearDown(s.close);
    final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
    // A bill first, so the ICICI card exists with its tail before a numberless
    // "towards ICICI Credit Card payment" arrives. Without it the two messages mint
    // two card rows and the fold cannot happen — which is a real behaviour, not a
    // test artefact, so the fixture states the realistic order.
    await s.ingest(
      externalId: 'sms_bill',
      sender: 'AD-ICICIB',
      body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
          'Due date 25-12-2026.',
      receivedAt: at - 86400000,
      engine: engine,
    );
    for (final (String id, String body, String sender) in <(String, String, String)>[
      (
        'bank',
        'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
            'Avl Bal INR 44,000.',
        'VM-ICICIB'
      ),
      (
        'card',
        'Payment of Rs 6,000.00 received on your ICICI Credit Card XX5005. Thank you.',
        'AD-ICICIB'
      ),
    ]) {
      await s.ingest(
        externalId: 'sms_$id',
        sender: sender,
        body: body,
        receivedAt: at,
        engine: engine,
      );
    }
    final List<Map<String, Object?>> pays = await s.db.query('card_payments');
    expect(pays, hasLength(1), reason: 'one payment seen from both sides');
    expect((pays.single['amount'] as num).toDouble(), 6000.0);

    // Only the bank side moved money out; the card confirmation is not a second
    // debit.
    final Map<String, Object?> ledger = await s.ledgerSummary();
    expect((ledger['cash_net'] as num).toDouble(), -6000.0);
  });
}
