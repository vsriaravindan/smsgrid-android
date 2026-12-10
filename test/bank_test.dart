/// Money parsing against real Indian bank and wallet message syntax.
///
/// This replaces the Python-derived transaction assertions in the golden corpus:
/// the reference implementation confused a credit limit with a spend, read
/// "Credit Card" as the verb "credit", and treated a card bill payment as
/// spending. Those are wrong, so the money contract is defined here instead.
///
/// Every case is a message a real Indian bank or wallet actually sends, with the
/// answer a person would give.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/money.dart';

final int kNow = DateTime.utc(2026, 12, 7, 12).millisecondsSinceEpoch;

Transaction? parse(String body) =>
    extractTransaction(body, nowMs: kNow, occurredAt: kNow);

void main() {
  group('ICICI Bank', () {
    test('credit-card spend reads the amount, not the available limit', () {
      final Transaction t = parse(
        'Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. '
        'Avl Lmt: Rs.99,900.00. To block card call 18001080.',
      )!;
      expect(t.amount, 100.0, reason: 'the amount is 100, not the 99,900 limit');
      expect(t.availableLimit, 99900.0);
      expect(t.balance, isNull, reason: 'a card limit is not an account balance');
      expect(t.direction, 'debit');
      expect(t.kind, 'spend');
      expect(t.instrument, 'credit_card');
      expect(t.account, 'XX1234');
    });

    test('"Credit Card" is not the verb "credit"', () {
      final Transaction t = parse(
        'ICICI Bank Credit Card XX1234: Rs 1,499.00 spent at AMAZON on 07-Dec-26. '
        'Available Credit Limit: INR 98,401.00',
      )!;
      expect(t.direction, 'debit', reason: 'a spend is a debit even from a credit card');
      expect(t.amount, 1499.0);
      expect(t.availableLimit, 98401.0);
      expect(t.merchant, 'Amazon');
      expect(t.category, 'shopping');
    });

    test('merchant stops at the next clause', () {
      final Transaction t = parse(
        'Your ICICI Bank Credit Card XX1234 has been used for a transaction of '
        'Rs.100 at SWIGGY. Available limit is Rs 99900.',
      )!;
      expect(t.merchant, 'Swiggy', reason: 'not "SWIGGY. Available"');
      expect(t.amount, 100.0);
      expect(t.availableLimit, 99900.0);
    });

    test('a card bill payment is not a spend', () {
      final Transaction t = parse(
        'ICICI Bank Credit Card XX1234: Payment of Rs.6,000.00 received. '
        'Total Amount Due is now Rs.2,000.00.',
      )!;
      expect(t.kind, 'card_payment');
      expect(t.amount, 6000.0);
      expect(t.dueAmount, 2000.0);
      expect(t.isSpend, isFalse);
    });

    test('account debit paid over UPI is an account movement', () {
      final Transaction t = parse(
        'ICICI Bank Acct XX123 debited Rs.500.00 on 07-Dec-26. UPI:9876543210@ybl. '
        'Avl Bal: Rs.12,345.67.',
      )!;
      expect(t.instrument, 'account');
      expect(t.method, 'upi');
      expect(t.amount, 500.0);
      expect(t.balance, 12345.67);
      expect(t.availableLimit, isNull);
    });
  });

  group('Slice', () {
    test('Slice card payment to itself with a limit', () {
      final Transaction t = parse(
        'Slice: You paid Rs.500 to Slice Card. Available limit: Rs.24,500',
      )!;
      expect(t.instrument, 'credit_card');
      expect(t.amount, 500.0);
      expect(t.availableLimit, 24500.0);
    });

    test('Slice spend at a merchant', () {
      final Transaction t = parse(
        'Your Slice Card has been used for Rs.250 at AMAZON. Available limit: Rs.24,250.',
      )!;
      expect(t.amount, 250.0);
      expect(t.merchant, 'Amazon');
      expect(t.availableLimit, 24250.0);
    });
  });

  group('Equitas Bank', () {
    test('debit with Avl Bal', () {
      final Transaction t = parse(
        'Your Equitas Bank A/c XX1234 debited Rs.100.00 on 07-12-26. Avl Bal Rs.5,000.00.',
      )!;
      expect(t.amount, 100.0);
      expect(t.balance, 5000.0);
      expect(t.instrument, 'account');
    });

    test('UPI debit keeps the account balance', () {
      final Transaction t = parse(
        'Equitas Bank: Rs.250.00 debited from A/c XX1234 via UPI. Avl Bal: Rs.4,750.00',
      )!;
      expect(t.amount, 250.0);
      expect(t.balance, 4750.0);
      expect(t.method, 'upi');
    });
  });

  group('IDFC FIRST Bank', () {
    test('account debit', () {
      final Transaction t = parse(
        'IDFC FIRST Bank: Rs.250.00 debited from A/c XX4321 on 07-12-26. '
        'Avl Bal: Rs.10,000.00.',
      )!;
      expect(t.amount, 250.0);
      expect(t.balance, 10000.0);
    });

    test('credit card spend with Available Limit', () {
      final Transaction t = parse(
        'IDFC FIRST Bank Credit Card XX9999: Rs.1,200 spent at FLIPKART. '
        'Available Limit: Rs.38,800.',
      )!;
      expect(t.instrument, 'credit_card');
      expect(t.amount, 1200.0);
      expect(t.availableLimit, 38800.0);
      expect(t.balance, isNull);
      expect(t.merchant, 'Flipkart');
    });
  });

  group('Indian Bank', () {
    test('debit with Bal', () {
      final Transaction t = parse(
        'Indian Bank: Rs.500 debited from your A/c XX1234 on 07-12-2026. Bal: Rs.4,500.',
      )!;
      expect(t.amount, 500.0);
      expect(t.balance, 4500.0);
    });

    test('credit with Bal', () {
      final Transaction t = parse(
        'INDIAN BANK: Your a/c XX1234 credited with Rs.10,000.00 on 07-12-26. '
        'Bal: Rs.14,500.00',
      )!;
      expect(t.direction, 'credit');
      expect(t.amount, 10000.0);
      expect(t.balance, 14500.0);
    });
  });

  group('Amazon Pay ICICI credit card', () {
    test('spend with available credit limit', () {
      final Transaction t = parse(
        'Amazon Pay ICICI Bank Credit Card XX1234: Rs.300 spent at Amazon. '
        'Available credit limit: Rs.9,700.',
      )!;
      expect(t.instrument, 'credit_card');
      expect(t.amount, 300.0);
      expect(t.availableLimit, 9700.0);
    });
  });

  group('RBL Bank credit card', () {
    test('spend at merchant', () {
      final Transaction t = parse(
        'RBL Bank Credit Card XX5678: Rs.999.00 spent at MYNTRA. '
        'Available Limit Rs.49,001.00.',
      )!;
      expect(t.amount, 999.0);
      expect(t.availableLimit, 49001.0);
      expect(t.merchant, 'Myntra');
    });

    test('bill payment with a due amount', () {
      final Transaction t = parse(
        'RBL Bank Credit Card XX5678: Payment of Rs.5,000 received. '
        'Total Amount Due Rs.1,000.',
      )!;
      expect(t.kind, 'card_payment');
      expect(t.amount, 5000.0);
      expect(t.dueAmount, 1000.0);
    });
  });

  group('Kotak Mahindra Bank', () {
    test('Available Balance is a balance, never a limit', () {
      final Transaction t = parse(
        'Kotak Bank: Rs.800 debited from your Kotak account XX5678 on 07-12-26. '
        'Available Balance: Rs.5,400.',
      )!;
      expect(t.balance, 5400.0);
      expect(t.availableLimit, isNull, reason: '"Available Balance" is not a credit limit');
    });

    test('credit with balance', () {
      final Transaction t = parse(
        'Kotak Mahindra Bank: Rs.1,500.00 credited to your account XX5678. '
        'Balance: Rs.6,900.00',
      )!;
      expect(t.direction, 'credit');
      expect(t.amount, 1500.0);
      expect(t.balance, 6900.0);
    });
  });

  group('wallets', () {
    test('MobiKwik spend with wallet balance', () {
      final Transaction t = parse(
        'Rs.200 paid to MobiKwik wallet from your ICICI Bank account. '
        'Wallet balance: Rs.350.',
      )!;
      expect(t.instrument, 'wallet');
      expect(t.amount, 200.0);
      expect(t.balance, 350.0);
    });

    test('MobiKwik top-up', () {
      final Transaction t = parse(
        'MobiKwik: Rs.500.00 received in your wallet from UPI. Wallet balance Rs.850.',
      )!;
      expect(t.direction, 'credit');
      expect(t.kind, 'wallet_topup');
      expect(t.amount, 500.0);
      expect(t.balance, 850.0);
    });

    test('Amazon Pay top-up with balance', () {
      final Transaction t = parse(
        'Amazon Pay: Rs.150 credited to your Amazon Pay balance. Balance: Rs.1,150.',
      )!;
      expect(t.instrument, 'wallet');
      expect(t.kind, 'wallet_topup');
      expect(t.amount, 150.0);
      expect(t.balance, 1150.0);
    });

    test('Amazon Pay spend', () {
      final Transaction t = parse(
        'Rs.200 debited from your Amazon Pay balance for your order.',
      )!;
      expect(t.instrument, 'wallet');
      expect(t.amount, 200.0);
      expect(t.direction, 'debit');
    });
  });

  group('UPI without an account reference', () {
    test('payment out', () {
      final Transaction t = parse(
        'Rs.100 paid to swiggy@ybl via UPI. UPI Ref 123456789012.',
      )!;
      expect(t.instrument, 'upi');
      expect(t.amount, 100.0);
      expect(t.direction, 'debit');
    });

    test('payment in', () {
      final Transaction t = parse(
        'You have received Rs.50 from ravi@oksbi via UPI.',
      )!;
      expect(t.instrument, 'upi');
      expect(t.direction, 'credit');
      expect(t.amount, 50.0);
    });
  });

  _realDeviceCases();

  group('bill payment reminders are not spending', () {
    // Straight off the owner's phone. A reminder that a card bill is due was being
    // recorded as a purchase of the bill amount, which is where the phantom
    // "- deducted" entries came from.
    test('"last day to pay ... bill of Rs X, ignore if already paid"', () {
      expect(
        extractTransaction(
          '30-Nov-2026 is the last day to pay ICICI Credit card bill of Rs. 95818.62. '
          'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if '
          'already paid.',
          nowMs: kNow,
        ),
        isNull,
        reason: 'a request to pay is not a payment',
      );
    });

    test('the same wording for a SLICE card', () {
      expect(
        extractTransaction(
          '20-Nov-2026 is the last day to pay SLICE Credit Card bill of Rs. 21699.69. '
          'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if '
          'already paid.',
          nowMs: kNow,
        ),
        isNull,
      );
    });

    test('a real spend that merely adds a nudge still counts', () {
      // The mirror image of the bug above: "pay now to avoid late fee" is bolted
      // onto genuine purchase alerts, and treating it as a reminder made a real
      // purchase disappear.
      final Transaction t = extractTransaction(
        'Rs 1,899.00 spent on your YES BANK Card XX8820 at FLIPKART on 26-Nov-26. '
        'Available limit Rs 58,100.00. Pay now to avoid late fee.',
        nowMs: kNow,
      )!;
      expect(t.amount, 1899.0);
      expect(t.direction, 'debit');
    });

    test('"kindly ignore if already paid" is never money moved', () {
      expect(
        extractTransaction(
          'Reminder: pay Rs.5,000 towards your credit card. Kindly ignore if already paid.',
          nowMs: kNow,
        ),
        isNull,
      );
    });
  });

  group('the reported bug, end to end', () {
    test('₹100 on a ₹1,00,000 limit never becomes −₹99,900', () {
      final Transaction t = parse(
        'Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. '
        'Available limit: Rs.99,900.00 (credit limit Rs.1,00,000.00).',
      )!;
      expect(t.amount, 100.0);
      expect(t.availableLimit, 99900.0);
      expect(t.amount, isNot(-99900.0));
      expect(t.direction, 'debit');
      expect(t.kind, 'spend');
    });
  });

  group('statements are not transactions', () {
    test('a due-date statement produces no movement', () {
      expect(
        parse('ICICI Bank Credit Card XX1234: Total Amount Due is Rs 4,500.00, '
            'Minimum Due Rs 450.00, due date 15-Dec-26.'),
        isNull,
      );
    });
  });

  // Two shapes of the same two events, which `isCashFlow` had exactly backwards.
  // Each one is a real Indian bank wording, and each is pinned here by name so a
  // later tidy-up of the predicate cannot quietly bring it back.
  group('which side of the ledger a message belongs to', () {
    test('a card-bill debit written as "your account" is money out of the bank', () {
      const String body = 'Rs 6,000.00 debited from your account towards your '
          'credit card payment. Avl Bal INR 44,000.';
      final Transaction t = parse(body)!;
      // The parser is not wrong here — it is a card payment, and it should stay
      // one, or the card screen loses the repayment. Only the cash-flow flag was.
      expect(t.kind, 'card_payment');
      expect(isCashFlow(body), isTrue,
          reason: 'the money left a bank account; saying otherwise hides ₹6,000');
    });

    test('a refund credited to the card account is not bank income', () {
      const String body = 'Rs 1,200.00 credited to your card account XX5005 as '
          'refund. Avl Limit: INR 99,000.';
      final Transaction t = parse(body)!;
      expect(t.kind, 'refund');
      expect(t.direction, 'credit');
      expect(isCashFlow(body), isFalse,
          reason: '"card account XX5005" is the card\'s account, not the bank one');
    });

    test('the two controls still read the way they always did', () {
      expect(
        isCashFlow('Rs 6,000 debited from A/c XX4321 towards credit card payment'),
        isTrue,
        reason: 'an A/c tail is the holder\'s bank account',
      );
      expect(
        isCashFlow('Rs.100.00 spent on your ICICI Bank Credit Card XX5005 at FLIPKART.'),
        isFalse,
        reason: 'a card purchase is card-side, whatever the bank\'s name',
      );
    });

    test('a card account and a bank account in one message is still card-side', () {
      // The card's account wins because it is the account the money landed in;
      // the bank account named beside it is where the statement lives.
      expect(
        isCashFlow('Refund of Rs 500 credited to your card account XX5005. '
            'Your account statement is available.'),
        isFalse,
      );
    });

    test('an invitation to pay from your account is not a bank debit', () {
      // The overreach this pins: `your account` matched anywhere at all, so a card
      // purchase read as money leaving the bank merely because the alert suggested
      // paying it off. The verb separates them — "spent" moved money, "pay" did not.
      const String purchase = 'Rs 1,899 spent on your ICICI Bank Credit Card '
          'XX5005 at FLIPKART. Pay now from your account.';
      expect(isCashFlow(purchase), isFalse,
          reason: 'nothing was debited from an account; the message only invites it');
      expect(
        isCashFlow('Rs 2,499 spent on your HDFC Bank Credit Card XX1234 at AMAZON. '
            'Avl Limit INR 50,000. Pay from your account to avoid interest.'),
        isFalse,
      );
    });

    test('a card named only by its masked tail is still a card', () {
      // No word "card", no "credit card", no limit, no account — just a masked
      // number. This one was failing for a reason of its own: the tail rule
      // required the literal word "card" before the digits.
      expect(isCashFlow('Rs 1,899 spent on XX8820 at FLIPKART. Pay now.'), isFalse);
    });

    test('a debit that names the account it left still wins over a card word', () {
      expect(
        isCashFlow('Rs 6,000.00 debited from your account towards your credit card '
            'payment. Avl Bal INR 44,000.'),
        isTrue,
        reason: 'the verb is debited and the account is named in the same sentence',
      );
    });
  });

  // The hard acceptance for `isCashFlow`: over every money row the three corpus
  // files really contain, the answer must be false on exactly the card-side rows
  // and true on every other one. The table below was produced by running the
  // predicate over those literals, then checked row by row against the SMS text —
  // it is a snapshot for the *regression*, not the evidence the predicate was
  // designed from. If a row flips, the predicate is wrong: fix it, do not edit
  // the expectation.
  group('cash flow, over the real corpus', () {
    const List<(String, bool)> rows = <(String, bool)>[
    ('Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. Avl Lmt: Rs.99,900.00. To block card call 18001080.', false),
    ('ICICI Bank Credit Card XX1234: Rs 1,499.00 spent at AMAZON on 07-Dec-26. Available Credit Limit: INR 98,401.00', false),
    ('Your ICICI Bank Credit Card XX1234 has been used for a transaction of Rs.100 at SWIGGY. Available limit is Rs 99900.', false),
    ('ICICI Bank Credit Card XX1234: Payment of Rs.6,000.00 received. Total Amount Due is now Rs.2,000.00.', false),
    ('ICICI Bank Acct XX123 debited Rs.500.00 on 07-Dec-26. UPI:9876543210@ybl. Avl Bal: Rs.12,345.67.', true),
    ('Slice: You paid Rs.500 to Slice Card. Available limit: Rs.24,500', false),
    ('Your Slice Card has been used for Rs.250 at AMAZON. Available limit: Rs.24,250.', false),
    ('Your Equitas Bank A/c XX1234 debited Rs.100.00 on 07-12-26. Avl Bal Rs.5,000.00.', true),
    ('Equitas Bank: Rs.250.00 debited from A/c XX1234 via UPI. Avl Bal: Rs.4,750.00', true),
    ('IDFC FIRST Bank: Rs.250.00 debited from A/c XX4321 on 07-12-26. Avl Bal: Rs.10,000.00.', true),
    ('IDFC FIRST Bank Credit Card XX9999: Rs.1,200 spent at FLIPKART. Available Limit: Rs.38,800.', false),
    ('Indian Bank: Rs.500 debited from your A/c XX1234 on 07-12-2026. Bal: Rs.4,500.', true),
    ('INDIAN BANK: Your a/c XX1234 credited with Rs.10,000.00 on 07-12-26. Bal: Rs.14,500.00', true),
    ('Amazon Pay ICICI Bank Credit Card XX1234: Rs.300 spent at Amazon. Available credit limit: Rs.9,700.', false),
    ('RBL Bank Credit Card XX5678: Rs.999.00 spent at MYNTRA. Available Limit Rs.49,001.00.', false),
    ('RBL Bank Credit Card XX5678: Payment of Rs.5,000 received. Total Amount Due Rs.1,000.', false),
    ('Kotak Bank: Rs.800 debited from your Kotak account XX5678 on 07-12-26. Available Balance: Rs.5,400.', true),
    ('Kotak Mahindra Bank: Rs.1,500.00 credited to your account XX5678. Balance: Rs.6,900.00', true),
    ('Rs.200 paid to MobiKwik wallet from your ICICI Bank account. Wallet balance: Rs.350.', true),
    ('MobiKwik: Rs.500.00 received in your wallet from UPI. Wallet balance Rs.850.', true),
    ('Amazon Pay: Rs.150 credited to your Amazon Pay balance. Balance: Rs.1,150.', true),
    ('Rs.200 debited from your Amazon Pay balance for your order.', true),
    ('Rs.100 paid to swiggy@ybl via UPI. UPI Ref 123456789012.', true),
    ('You have received Rs.50 from ravi@oksbi via UPI.', true),
    ('Rs 1,899.00 spent on your YES BANK Card XX8820 at FLIPKART on 26-Nov-26. Available limit Rs 58,100.00. Pay now to avoid late fee.', false),
    ('Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. Available limit: Rs.99,900.00 (credit limit Rs.1,00,000.00).', false),
    ('AMAZON PAY IN E COMMERC refund of Rs 799.28 credited to your ICICI Bank Credit Card XX5005 on 05-DEC-26.', false),
    ('INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26 on AMAZON PAY IN E. Avl Limit: INR 1,16,125.69. If not you, call 1800 2662/SMS BLOCK 5005 to 9215676766.', false),
    ('INR 162.00 spent using ICICI Bank Card XX5005 on 06-Dec-26 on RAZ*Swiggy. Avl Limit: INR 1,17,056.69.', false),
    ('Dear Customer, We have received a payment of INR 5223.00 with Receipt ID pay_U7IdROmBqAEZju, on 03-Dec-2026 against your Loan A/C no. 13143062 Credit Saison', true),
    ('Repayment of Rs.200 received for the slice credit card. The amount has been credited to your card account - slice', false),
    ('INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26. Avl Limit: INR 1,16,125.69.', false),
    ('Rs 500 debited from your ICICI Bank A/c XX3202', true),
    ('Payment of Rs 500 received on your ICICI Credit Card XX5005. Thank you.', false),
    ('Rs 500 debited from A/c XX3202 towards ICICI Credit Card XX5005 payment', true),
    ('Payment of Rs 500 received on your ICICI Credit Card XX5005', false),
    ('Payment of Rs 700 received on your ICICI Credit Card XX5005', false),
    ('We have received a payment of INR 5223.00 against your Loan A/C no. 13143062', true),
    ('Your SBI account XX4409 has been debited by Rs 4,200.00 on 22Nov26 towards SIP AUTOPAY (MUTUAL FUND).', true),
    // Two wordings QA found that the predicate got backwards. Both are shapes
    // Indian banks really send: the same card-bill debit written as "your
    // account" instead of "A/c XX####", and a refund that lands on the card's
    // own account rather than the holder's bank account.
    ('Rs 6,000.00 debited from your account towards your credit card payment. Avl Bal INR 44,000.', true),
    ('Rs 1,200.00 credited to your card account XX5005 as refund. Avl Limit: INR 99,000.', false),
    // The three QA caught the other way round: a card purchase whose alert merely
    // invites payment from an account. Matching the word "account" on its own read
    // every one of these as money leaving the bank.
    ('Rs 1,899 spent on your ICICI Bank Credit Card XX5005 at FLIPKART. Pay now from your account.', false),
    ('Rs 1,899 spent on XX8820 at FLIPKART. Pay now.', false),
    ('Rs 2,499 spent on your HDFC Bank Credit Card XX1234 at AMAZON. Avl Limit INR 50,000. Pay from your account to avoid interest.', false),
    ];

    test('names the right side of every money row', () {
      int bank = 0;
      int card = 0;
      final List<String> flipped = <String>[];
      for (final (String body, bool expected) in rows) {
        final bool actual = isCashFlow(body);
        if (actual != expected) flipped.add('${expected ? "bank" : "card"} → $actual: $body');
        if (actual) {
          bank++;
        } else {
          card++;
        }
      }
      expect(flipped, isEmpty, reason: 'rows that changed side: ${flipped.join(" | ")}');
      expect(bank + card, rows.length);
      expect(card, 24, reason: 'the card-side rows in the corpus');
      expect(bank, 20, reason: 'everything else that moved money');
    });

    test('every row in the table still parses as money', () {
      for (final (String body, bool _) in rows) {
        expect(parse(body), isNotNull, reason: 'not a money row: $body');
      }
    });
  });
}

/// Cases taken from real messages on the owner's phone (Dec 2026). Each one was
/// wrong in the shipped build, so each one is pinned here.
void _realDeviceCases() {
  group('real device messages', () {
    test('a refund credited to a card is a refund, not a bill payment', () {
      final Transaction t = extractTransaction(
        'AMAZON PAY IN E COMMERC refund of Rs 799.28 credited to your '
        'ICICI Bank Credit Card XX5005 on 05-DEC-26.',
        nowMs: kNow,
      )!;
      expect(t.amount, 799.28);
      expect(t.instrument, 'credit_card');
      expect(t.kind, 'refund', reason: 'money came back, it did not go out');
      expect(t.direction, 'credit');
    });

    test('"ICICI Bank Card" is a credit card even when the merchant is Amazon Pay', () {
      final Transaction t = extractTransaction(
        'INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26 on AMAZON PAY '
        'IN E. Avl Limit: INR 1,16,125.69. If not you, call 1800 2662/SMS BLOCK '
        '5005 to 9215676766.',
        nowMs: kNow,
      )!;
      expect(t.amount, 700.0);
      expect(t.instrument, 'credit_card',
          reason: 'AMAZON PAY here is the shop, not the wallet');
      expect(t.availableLimit, 116125.69);
      expect(t.account, 'XX5005');
    });

    test('a card spend at a starred merchant keeps the merchant and the limit', () {
      final Transaction t = extractTransaction(
        'INR 162.00 spent using ICICI Bank Card XX5005 on 06-Dec-26 on RAZ*Swiggy. '
        'Avl Limit: INR 1,17,056.69.',
        nowMs: kNow,
      )!;
      expect(t.amount, 162.0);
      expect(t.availableLimit, 117056.69);
      expect(t.merchant?.toLowerCase(), contains('swiggy'));
    });

    test('lender-side "we have received your payment" is money OUT', () {
      final Transaction t = extractTransaction(
        'Dear Customer, We have received a payment of INR 5223.00 with Receipt ID '
        'pay_U7IdROmBqAEZju, on 03-Dec-2026 against your Loan A/C no. 13143062 '
        'Credit Saison',
        nowMs: kNow,
      )!;
      expect(t.amount, 5223.0);
      expect(t.direction, 'debit',
          reason: 'the lender received it; the customer paid it');
      expect(t.kind, 'loan_payment');
    });

    test('a slice card repayment is a card payment, not income', () {
      final Transaction t = extractTransaction(
        'Repayment of Rs.200 received for the slice credit card. The amount has '
        'been credited to your card account - slice',
        nowMs: kNow,
      )!;
      expect(t.amount, 200.0);
      expect(t.direction, 'debit');
      expect(t.kind, 'card_payment');
      expect(t.instrument, 'credit_card');
    });

    test('a limit is never the transaction amount', () {
      final Transaction t = extractTransaction(
        'INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26. '
        'Avl Limit: INR 1,16,125.69.',
        nowMs: kNow,
      )!;
      expect(t.amount, 700.0, reason: 'not 116125.69');
      expect(t.amount, isNot(t.availableLimit));
    });
  });
}
