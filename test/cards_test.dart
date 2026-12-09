/// Credit-card cycle logic: one bill per cycle, one payment per repayment.
///
/// The two failure modes that matter are both about counting the same thing
/// twice, so every case here is a duplicate that must collapse.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/cards.dart';

final int kNow = DateTime.utc(2026, 12, 9, 12).millisecondsSinceEpoch;

void main() {
  group('card identity', () {
    test('the four cards in use are told apart', () {
      expect(cardOf('Your ICICI Bank Credit Card XX5005 total due Rs 60000')?.key,
          'icici|5005');
      expect(cardOf('slice credit card repayment of Rs 200')?.issuer, 'slice');
      expect(cardOf('RBL Bank SaveMax Credit Card XX1234 bill generated')?.label,
          'SaveMax');
      expect(cardOf('ICICI Amazon Pay Credit Card XX8888 statement')?.label,
          'Amazon Pay');
      expect(cardOf('ICICI Bank Coral Credit Card XX2222')?.label, 'Coral');
    });

    test('a bank account message is not a card message', () {
      expect(cardOf('Rs 500 debited from your ICICI Bank A/c XX3202'), isNull);
    });
  });

  group('bills', () {
    test('"due for 60k" is sixty thousand, not sixty', () {
      final BillNotice? bill = billOf(
          'Your ICICI Bank Credit Card XX5005 is due for 60k. Pay now.',
          nowMs: kNow);
      expect(bill, isNotNull);
      expect(bill!.dueAmount, 60000);
    });

    test('a lakh shorthand is expanded', () {
      final BillNotice? bill = billOf(
          'ICICI Credit Card XX5005 total amount due is 1.5L', nowMs: kNow);
      expect(bill!.dueAmount, 150000);
    });

    test('the same bill announced by three merchants is one cycle', () {
      final List<String> messages = <String>[
        'Your ICICI Bank Credit Card XX5005 is due for 60k. Pay now to avoid late fee.',
        'Reminder: ICICI Credit Card XX5005 amount due Rs 60,000. Due date 25-12-2026.',
        'ICICI Bank Credit Card XX5005 total amount due is Rs.60,000 on 25 Dec 2026',
      ];
      final Set<String> cycles = <String>{};
      for (final String body in messages) {
        final BillNotice? bill = billOf(body, nowMs: kNow);
        expect(bill, isNotNull, reason: 'should parse: $body');
        expect(bill!.dueAmount, 60000, reason: body);
        cycles.add('${bill.card.key}|${bill.cycleKey}');
      }
      expect(cycles, hasLength(1), reason: 'one debt, one cycle key');
    });

    test('a statement with a minimum due keeps the total, not the minimum', () {
      final BillNotice? bill = billOf(
        'Your ICICI Bank Credit Card XX5005 statement for Nov 2026 has been '
        'generated. Total Amount Due is now Rs.60,000.00, minimum due Rs.3,000.00, '
        'due date 25-12-2026.',
        nowMs: kNow,
      );
      expect(bill!.dueAmount, 60000);
      expect(bill.minimumDue, 3000);
    });

    test('a repayment confirmation is not a new bill', () {
      expect(
        billOf('Payment of Rs 500 received on your ICICI Credit Card XX5005. Thank you.',
            nowMs: kNow),
        isNull,
      );
    });
  });

  group('payments', () {
    test('the bank debit and the card credit are one payment', () {
      const int at = 1796600000000;
      final PaymentNotice? bank = paymentOf(
        'Rs 500 debited from A/c XX3202 towards ICICI Credit Card XX5005 payment',
        nowMs: at,
      );
      final PaymentNotice? card = paymentOf(
        'Payment of Rs 500 received on your ICICI Credit Card XX5005. Thank you.',
        nowMs: at,
      );
      expect(bank, isNotNull);
      expect(card, isNotNull);
      expect(bank!.amount, card!.amount);
      expect(bank.source, 'bank');
      expect(card.source, 'card');

      // Same card, same amount, same day: one key, therefore one payment.
      expect(
        paymentKey(bank.card, bank.amount, at),
        paymentKey(card.card, card.amount, at),
      );
    });

    test('the same amount on a different day is a different payment', () {
      const int day1 = 1796600000000;
      const int day2 = day1 + 86400000;
      final PaymentNotice? p = paymentOf(
        'Payment of Rs 500 received on your ICICI Credit Card XX5005', nowMs: day1);
      expect(paymentKey(p!.card, p.amount, day1),
          isNot(paymentKey(p.card, p.amount, day2)));
    });

    test('two different amounts on one day are two payments', () {
      const int at = 1796600000000;
      final PaymentNotice? a = paymentOf(
        'Payment of Rs 500 received on your ICICI Credit Card XX5005', nowMs: at);
      final PaymentNotice? b = paymentOf(
        'Payment of Rs 700 received on your ICICI Credit Card XX5005', nowMs: at);
      expect(paymentKey(a!.card, a.amount, at),
          isNot(paymentKey(b!.card, b.amount, at)));
    });

    test('a loan instalment is not a card payment', () {
      expect(
        paymentOf(
          'We have received a payment of INR 5223.00 against your Loan A/C no. 13143062',
          nowMs: kNow,
        ),
        isNull,
      );
    });
  });
}
