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
}
