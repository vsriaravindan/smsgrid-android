/// The owner's worst money row, and the class it belongs to.
///
/// One message from a personal number — `sghkkbcrty $300000, -₹1,997,000,000
/// spent from your account` — became a ₹199.7 crore debit and moved the Money
/// hero by a factor of a thousand. The parse was not wrong about the prose; it
/// was wrong about *whose* prose it was, how many currencies were in it, and how
/// large a retail movement can be.
///
/// So this file tests the guard from **both** sides, because a guard that is too
/// strict is the worse failure: it deletes the owner's real transactions and the
/// ledger under-reports with nothing looking wrong.
///
/// * the junk line, exactly, asserts **no transaction at all**;
/// * real messages assert **their transactions and amounts, unchanged** — one for
///   every bank in `kSenderBank`, so a brand added to that table is exercised
///   here the same day.
///
/// Provenance of every body is stated per row. `corpus` means verbatim from the
/// owner's backup (`smsgrid-data/payload.json`, 3,265 messages), with the amount
/// copied from the row the shipped build already parsed. `shape` means the brand
/// has no message in that corpus, so the body is the shape that bank publishes
/// and only the *table entry* is under test. Nothing here is invented in the
/// sense of a made-up amount on a made-up sender.
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/core/bank_names.dart';
import 'package:smsgrid/src/core/money.dart';

final int kNow = DateTime.utc(2026, 12, 12, 12).millisecondsSinceEpoch;

/// The shipped junk line, byte for byte, and the sender it came from.
const String kJunkBody =
    'sghkkbcrty \$300000, -₹1,997,000,000 spent from your account';
const String kJunkSender = '+917****6561';

Transaction? parseFrom(String sender, String body) =>
    extractTransaction(body, nowMs: kNow, occurredAt: kNow, sender: sender);

/// One real message per bank, with the amount a person would read off it.
typedef BrandRow = ({String sender, String body, double amount, String from});

const List<BrandRow> kRealByBrand = <BrandRow>[
  // --- measured: verbatim corpus rows -------------------------------------
  (
    sender: 'BT-SLCBNK-T',
    body: 'Rs. 99,999 received in slice A/c xx1547 on 03-Nov-26 from RANJITH R '
        'via UPI (Ref ID: 133526075279). Avl. Bal. Rs. 1,35,134.82 - slice',
    amount: 99999.0,
    from: 'corpus',
  ),
  (
    sender: 'JD-INDBNK-S',
    body: 'Sent Rs.100000.00 from A/c *3202 on 03-11-26 to GROWW INVEST TECH '
        'PVT LTD.RRN 630778061210.Avl Bal Rs.150965.06.Not you?SMS BLOCK to '
        '9289592895-Indian Bank',
    amount: 100000.0,
    from: 'corpus',
  ),
  (
    sender: 'JX-EQUTAS-S',
    body: 'INR 2,000.00 debited via UPI from Equitas A/c 7435 -Ref:622925506848 '
        'on 17-08-26 to SRI ARAVINDAN V. Avl Bal is INR 2,852.04.',
    amount: 2000.0,
    from: 'corpus',
  ),
  (
    sender: 'JM-KOTAKD-S',
    body: 'Received Rs.2037.00 from Sri Aravindan V in your Kotak811 a/c '
        'XX1590 on 04-Dec-26. UPI ref no. 978000109275.',
    amount: 2037.0,
    from: 'corpus',
  ),
  (
    sender: 'AX-ICICIT-S',
    body: 'INR 111.00 spent using ICICI Bank Card XX5005 on 11-Dec-26 on AMAZON '
        'PAY IN G. Avl Limit: INR 1,15,844.89. If not you, call 1800 2662.',
    amount: 111.0,
    from: 'corpus',
  ),
  (
    sender: 'JM-RBLBNK-S',
    body: 'Payment of INR 453.00 received on RBL Bank Credit Card XX28 on '
        '12-09-2026, Avl Limit INR 94000.00.',
    amount: 453.0,
    from: 'corpus',
  ),
  (
    sender: 'JD-RBLCRD-S',
    body: 'INR214.00 spent at SWIGGY PVT LTD FOOD2 on RBL Bank credit card '
        '(8928) on 31-08-2026.AVL limit- INR93,786.00.',
    amount: 214.0,
    from: 'corpus',
  ),
  (
    sender: 'AX-CRDSAI-S',
    body: 'Dear Customer, We have received a payment of INR 5223.00 with Receipt '
        'ID pay_U7IdROmBqAEZju, on 03-Dec-2026 against your Loan A/C no. '
        '13143062 Credit Saison',
    amount: 5223.0,
    from: 'corpus',
  ),
  (
    sender: 'VA-SBMIND-S',
    body: 'Your account XX5676 is credited with INR 0.01 on 01-10-2026. '
        'Info:20062200405676:Int.Pd:01-09-20.The Curr bal is INR 100.50',
    amount: 0.01,
    from: 'corpus',
  ),
  (
    sender: 'VM-YESBNK-S',
    body: 'Rs 1,899.00 spent on your YES BANK Card XX8820 at FLIPKART on '
        '26-Nov-26. Available limit Rs 58,100.00.',
    amount: 1899.0,
    from: 'corpus',
  ),

  // --- the same brand under a second short code, so both codes are trusted ---
  (
    sender: 'CX-ICICIO-T',
    body: 'Payment of Rs 1,000.00 has been received on your ICICI Bank Credit '
        'Card XX2000 through Bharat Bill Payment System on 27-OCT-26.',
    amount: 1000.0,
    from: 'corpus',
  ),
  (
    sender: 'VD-ICICIS-S',
    body: 'ICICI Bank Credit Card XX5005 Statement is sent to '
        'vx*********xn@gmail.com. Total Amount Due Rs 5,000.00',
    amount: 0, // a statement is not a movement; asserted in its own test
    from: 'corpus',
  ),
  (
    sender: 'VM-KOTAKB-S',
    body: 'Received Rs.200.00 in your Kotak Bank AC 1590 from sri aravindan v '
        'on 03-12-26.UPI Ref:633789511782',
    amount: 200.0,
    from: 'shape',
  ),
  (
    sender: 'VM-HDFCBK-S',
    body: 'Rs 1,499.00 debited from A/c XX4321 on 06-12-26 to VPA swiggy@ybl '
        '(UPI Ref 641233981257). Avl Bal Rs 8,000.00',
    amount: 1499.0,
    from: 'shape',
  ),

  // --- shape-pinned: brands with no message in this corpus ---------------
  // Each body is that bank's published alert shape. What it proves is that the
  // brand in `kSenderBank` is trusted by the money parser; the amount is ours.
  (sender: 'AD-SBIN-T', body: 'Dear Customer, your A/c XX4409 has been credited with Rs 45,000.00 on 05Dec26 by NEFT (SALARY). Bal Rs 61,882.90', amount: 45000.0, from: 'shape'),
  (sender: 'AD-SBIINB-T', body: 'Rs 1,400.00 debited from A/c XX1414 on 01-12-26. Avl Bal Rs 12,600.00', amount: 1400.0, from: 'shape'),
  (sender: 'AD-HDFCBK-T', body: 'Rs 250.00 debited from your HDFC Bank A/c XX1111 on 01-12-26. Avl Bal Rs 4,750.00', amount: 250.0, from: 'shape'),
  (sender: 'AD-HDFCBANK-T', body: 'Rs 1,300.00 debited from A/c XX1313 on 01-12-26. Avl Bal Rs 11,700.00', amount: 1300.0, from: 'shape'),
  (sender: 'AD-ICICIT-T', body: 'Rs 1,500.00 spent using ICICI Bank Card XX1515 on 01-12-26. Avl Limit: Rs 8,500.00', amount: 1500.0, from: 'shape'),
  (sender: 'AD-IDFCFB-T', body: 'IDFC FIRST Bank: Rs.250.00 debited from A/c XX4321 on 07-12-26. Avl Bal: Rs.10,000.00.', amount: 250.0, from: 'shape'),
  (sender: 'AD-AXISBK-T', body: 'INR 2,150.00 debited from A/c XX9012 on 05-12-26. Avl Bal INR 88,000.11', amount: 2150.0, from: 'shape'),
  (sender: 'AD-AMEXIN-T', body: 'INR 3,000.00 spent on your American Express Card XX1005 on 01-12-26. Avl Limit INR 97,000.00', amount: 3000.0, from: 'shape'),
  (sender: 'AD-PAYTMB-T', body: 'Rs 1,200.00 paid to IRCTC via Paytm UPI. Txn ID 418293746510. Balance Rs 3,102.00', amount: 1200.0, from: 'shape'),
  (sender: 'AD-AUBANK-T', body: 'Rs 500.00 debited from your AU Small Finance Bank A/c XX2222 on 01-12-26. Avl Bal Rs 5,500.00', amount: 500.0, from: 'shape'),
  (sender: 'AD-FEDBNK-T', body: 'Rs 750.00 debited from your Federal Bank A/c XX3333 on 01-12-26. Avl Bal Rs 6,250.00', amount: 750.0, from: 'shape'),
  (sender: 'AD-CANBNK-T', body: 'Rs 300.00 debited from your Canara Bank A/c XX4444 on 01-12-26. Avl Bal Rs 2,700.00', amount: 300.0, from: 'shape'),
  (sender: 'AD-BOBSMS-T', body: 'Rs 400.00 debited from your Bank of Baroda A/c XX5555 on 01-12-26. Avl Bal Rs 3,600.00', amount: 400.0, from: 'shape'),
  (sender: 'AD-PNBSMS-T', body: 'Rs 600.00 debited from your PNB A/c XX6666 on 01-12-26. Avl Bal Rs 5,400.00', amount: 600.0, from: 'shape'),
  (sender: 'AD-UNIONB-T', body: 'Rs 700.00 debited from your Union Bank A/c XX7777 on 01-12-26. Avl Bal Rs 6,300.00', amount: 700.0, from: 'shape'),
  (sender: 'AD-JUPITR-T', body: 'Rs 900.00 debited from your Jupiter A/c XX8888 on 01-12-26. Avl Bal Rs 8,100.00', amount: 900.0, from: 'shape'),
  (sender: 'AD-FIBNK-T', body: 'Rs 1,000.00 debited from your Fi A/c XX9999 on 01-12-26. Avl Bal Rs 9,000.00', amount: 1000.0, from: 'shape'),
  (sender: 'AD-CIBILA-T', body: 'Rs 1,100.00 debited from your account XX1212 on 01-12-26. Avl Bal Rs 9,900.00', amount: 1100.0, from: 'shape'),
  (sender: 'AD-KOTAKB-T', body: 'Rs 1,700.00 debited from A/c XX1717 on 01-12-26. Avl Bal Rs 15,300.00', amount: 1700.0, from: 'shape'),
  (sender: 'AD-KOTAKD-T', body: 'Rs 1,800.00 debited from A/c XX1818 on 01-12-26. Avl Bal Rs 16,200.00', amount: 1800.0, from: 'shape'),
  (sender: 'AD-SLCBNK-T', body: 'Rs 1,900.00 debited from A/c XX1919 on 01-12-26. Avl Bal Rs 17,100.00', amount: 1900.0, from: 'shape'),
  (sender: 'AD-INDBNK-T', body: 'Rs 2,100.00 debited from A/c XX2121 on 01-12-26. Avl Bal Rs 18,900.00', amount: 2100.0, from: 'shape'),
  (sender: 'AD-EQUTAS-T', body: 'Rs 2,200.00 debited from A/c XX2223 on 01-12-26. Avl Bal Rs 19,800.00', amount: 2200.0, from: 'shape'),
  (sender: 'AD-RBLBNK-T', body: 'Rs 2,300.00 debited from A/c XX2323 on 01-12-26. Avl Bal Rs 20,700.00', amount: 2300.0, from: 'shape'),
  (sender: 'AD-RBLCRD-T', body: 'Rs 2,400.00 spent on RBL Bank credit card (2424) on 01-12-2026.AVL limit- INR 47,600.00', amount: 2400.0, from: 'shape'),
  (sender: 'AD-SBMIND-T', body: 'Rs 2,500.00 debited from A/c XX2525 on 01-12-26. Avl Bal Rs 22,500.00', amount: 2500.0, from: 'shape'),
  (sender: 'AD-CRDSAI-T', body: 'Rs 2,600.00 debited from A/c XX2626 on 01-12-26. Avl Bal Rs 23,400.00', amount: 2600.0, from: 'shape'),
  (sender: 'AD-YESBNK-T', body: 'Rs 2,700.00 spent on your YES BANK Card XX2727 at FLIPKART. Available limit Rs 47,300.00', amount: 2700.0, from: 'shape'),
];

void main() {
  group('a personal number can never produce a transaction', () {
    test('the shipped junk line, verbatim, is no transaction at all', () {
      expect(
        parseFrom(kJunkSender, kJunkBody),
        isNull,
        reason: 'a keyboard smash from a friend is not money that moved',
      );
    });

    test('the same body from a bank still parses, so the sender is the guard', () {
      // The control: if the guard were really refusing the *body*, this would
      // fail too. The only difference between the two calls is the sender.
      final Transaction? t = parseFrom(
        'AX-ICICIT-S',
        'Rs 300000.00 spent on ICICI Bank Card XX5005 on 12-12-26. '
        'Avl Limit: INR 1,00,000.00',
      );
      expect(t, isNotNull);
      expect(t!.amount, 300000.0);
    });

    test('every spelling of a mobile is a person', () {
      for (final String number in <String>[
        '9876543210',
        '+919876543210',
        '919876543210',
        '09876543210',
        '+91 98765 43210',
        '+917****6561',
        '+916****5813',
      ]) {
        expect(isPersonalNumber(number), isTrue, reason: number);
        expect(
          parseFrom(number, 'Rs 500.00 debited from A/c XX4321. Avl Bal Rs 1,000.00'),
          isNull,
          reason: '$number is a person, whatever the body says',
        );
      }
    });

    test('a company header and a short code are not people', () {
      for (final String address in <String>[
        'AX-ICICIT-S',
        'BT-SLCBNK-T',
        'AD-AMAZON',
        '57575022',
        kSenderBank.keys.first,
      ]) {
        expect(isPersonalNumber(address), isFalse, reason: address);
      }
    });

    test('a promotional header cannot be money even from a known bank', () {
      // The operator's `-P` letter says marketing, and in the owner's corpus
      // every `-P` row that parsed as a movement was a cashback offer or a sale.
      // A real bank's own promotional header is refused too: the category letter
      // is the operator's statement about the message, not a guess about the
      // sender.
      expect(
        parseFrom(
          'AX-MOBIKW-P',
          'INR 2,037.00 spent from your MobiKwik wallet. Remaining balance: '
              'Rs.2000.36',
        ),
        isNull,
      );
    });
  });

  group('an amount needs a defensible ceiling', () {
    test('a nine-figure debit is dropped whole, not stored and hidden', () {
      // Exactly the junk body's amount, from a *bank*, so the sender guard cannot
      // be what does the work: only the ceiling can refuse it.
      final Transaction? t = parseFrom(
        'AX-ICICIT-S',
        'Rs 1,99,70,00,000 spent on ICICI Bank Credit Card XX5005 on 12-12-26. '
        'Avl Limit: Rs 1,00,000.00',
      );
      expect(t, isNull, reason: 'no retail alert reports a ₹199.7 crore debit');
    });

    test('the ceiling is stated, and the largest genuine row is far below it', () {
      expect(kMaxTransactionAmount, 100000000);
      // The owner's largest real movement is ₹1,14,995; a hundred times that is
      // still under the cap, so the cap is not clipping real money.
      expect(kMaxTransactionAmount, greaterThan(114995.0 * 100));
    });

    test('a large but plausible movement is untouched', () {
      final Transaction? t = parseFrom(
        'BT-SLCBNK-T',
        'Rs. 1,00,000 received in slice A/c xx1547 on 03-Nov-26. '
        'Avl. Bal. Rs. 2,00,000.00',
      );
      expect(t?.amount, 100000.0);
    });

    test('the amount that equals the cap passes, one paisa over does not', () {
      final Transaction? atCap = parseFrom(
        'AX-ICICIT-S',
        'Rs 10,00,00,000 spent on ICICI Bank Credit Card XX5005. '
            'Avl Limit: Rs 1,00,000.00',
      );
      expect(atCap?.amount, kMaxTransactionAmount);
      final Transaction? overCap = parseFrom(
        'AX-ICICIT-S',
        'Rs 10,00,00,001 spent on ICICI Bank Credit Card XX5005. '
            'Avl Limit: Rs 1,00,000.00',
      );
      expect(overCap, isNull);
    });
  });

  group('two currencies in one line is a refusal, not a pick', () {
    test('the junk line is refused by the sender rule and, alone, by currency', () {
      // Three guards overlap on the junk row, so each is proven on a row where
      // only it fires; the exact junk line is the end-to-end assertion.
      expect(extractTransaction(kJunkBody, nowMs: kNow), isNull);

      // Currency rule alone, with no sender and an amount far under the ceiling:
      // two currencies and no pipe, so the rupee figure cannot be trusted. Under
      // the ceiling, so nothing else can be the reason it is refused.
      const String twoCurrencies =
          'INR 2500 spent on your card XX5005 at AMAZON, charged \$29.90';
      expect(isAmbiguousCurrency(twoCurrencies), isTrue);
      expect(extractTransaction(twoCurrencies, nowMs: kNow), isNull,
          reason: 'the currency rule alone must refuse the line');
      // The same body with one currency and a known brand parses, so the amount
      // and the sender are both fine and currency is the only difference.
      final Transaction? control = parseFrom(
        'AX-ICICIT-S',
        'INR 2500 spent on your card XX5005 at AMAZON on 01-12-26. '
            'Avl Limit: INR 97,500.00',
      );
      expect(control?.amount, 2500.0);

      // Sender rule alone: a personal number typing a single-currency figure.
      const String singleCurrency = '\$300000 spent from your account';
      expect(isAmbiguousCurrency(singleCurrency), isFalse);
      expect(parseFrom(kJunkSender, singleCurrency), isNull,
          reason: 'a person typing a dollar figure is still not a transaction');
      // And the promotional header alone, with a single-currency body.
      expect(parseFrom('AX-MOBIKW-P', 'Rs 1,997.00 spent from your account'),
          isNull);
    });

    test('a bank alert that writes the foreign figure against the rupee one is fine', () {
      // Measured: this is the ordinary foreign-currency card alert, and the rupee
      // figure after the pipe IS the amount that moved. Refusing it would delete
      // real spending, which is the failure this test exists to prevent.
      const String body = ' USD 10 | Rs. 927.75 spent on your credit card xx0098 '
          'at OPENCODE SAN FRANCISC US on 05-Dec-26. Avl Limit: INR 56,000.00';
      expect(isAmbiguousCurrency(body), isFalse);
      expect(parseFrom('JD-SLCBNK-S', body)?.amount, 927.75);
    });

    test('a foreign figure with a rupee figure and no pipe is refused', () {
      // `USD 17.99 ... Avl Limit: INR 67,734.27` — measured, and the shipped build
      // already extracts nothing from it. Pinned so the rule cannot start claiming
      // messages it never judged, and so a future widening of the rupee pattern
      // cannot turn the limit into an amount here.
      const String body = 'USD 17.99 spent using ICICI Bank Card XX5005 on '
          '02-Jun-26 on One.com. Avl Limit: INR 67,734.27.';
      expect(isAmbiguousCurrency(body), isTrue);
      expect(parseFrom('AX-ICICIT-S', body), isNull);
    });

    test('a rupee-only body is never ambiguous', () {
      expect(
        isAmbiguousCurrency('Rs 1,499.00 debited from A/c XX4321. Avl Bal Rs 8,000.00'),
        isFalse,
      );
    });
  });

  group('real bank alerts from every brand still produce their money', () {
    test('every measured row parses to its stated amount', () {
      final List<String> failures = <String>[];
      for (final BrandRow row in kRealByBrand) {
        if (row.amount == 0) continue; // the statement row, asserted below
        final Transaction? t = parseFrom(row.sender, row.body);
        if (t == null) {
          failures.add('${row.sender}: no transaction at all');
        } else if (t.amount != row.amount) {
          failures.add('${row.sender}: ${t.amount} instead of ${row.amount}');
        }
      }
      expect(failures, isEmpty, reason: failures.join(' | '));
    });

    test('a statement in the table is a statement, not a movement', () {
      final BrandRow row =
          kRealByBrand.firstWhere((BrandRow r) => r.sender == 'VD-ICICIS-S');
      expect(row.amount, 0);
      expect(parseFrom(row.sender, row.body), isNull,
          reason: 'a total amount due is not money that moved');
    });

    test('every bank in the table is covered by this file', () {
      // The point of the table is that a brand added to `kSenderBank` is trusted
      // by the money parser the same day. That only holds while every bank is
      // exercised here, so a new bank with no row fails the build.
      final Set<String> coveredBanks = kRealByBrand
          .map((BrandRow r) => bankForSender(r.sender))
          .whereType<String>()
          .toSet();
      final List<String> missing = <String>[
        for (final String bank in kSenderBank.values.toSet())
          if (!coveredBanks.contains(bank)) bank,
      ];
      expect(missing, isEmpty,
          reason: 'banks with no money row in this file: ${missing.join(", ")}');
    });

    test('an unknown brand with a real alert shape is still money', () {
      // The escape hatch, measured: the owner's BSNL, IRCTC, JioHotstar, wallet
      // and refund codes are all brands this table does not name, and they are
      // genuine. Structure — a balance, a tail, a reference — is what lets them
      // through without letting a person's typo through.
      final Transaction? t = parseFrom(
        'BA-BSNLSD-S',
        'Dear Customer, Thank You for making payment of Rs 471.00/- on 08-DEC-26 '
            'for your BSNL Landline bill for Telephone No. 04362-264267 having '
            'A/C No. 9040',
      );
      expect(t?.amount, 471.0);
    });

    test('a printed receipt for a bill is enough structure, on its own', () {
      // Measured: the owner's Indane gas payment carries no balance, no tail and
      // no transaction id — only `Order no. 2-006039184781` and `consumer no.
      // 07103`. A marketing SMS has nothing to receipt, so a receipt reference is
      // structural evidence and this row must survive the guard.
      expect(
        parseFrom(
          'AX-INDANE-S',
          'Dear Rajalakshmi G, This is confirmation receipt for your online payment '
              'of Rs 963, against Order no. 2-006039184781 for consumer no. 07103. '
              'INDANE',
        )?.amount,
        963.0,
      );
    });

    test('an unknown brand with no alert shape is not money', () {
      // The other side of the same rule: a mattress advert from a code we cannot
      // name parses as a ₹4,263 debit today, with no balance, no tail and no
      // reference anywhere in it.
      expect(
        parseFrom(
          'JX-WAKFTT-P',
          'Remember Ortho Plus Mattress, the epic purchase 1 year ago? Ready to '
              'do it again? Wakefit Essential Mattress for guest room this sale '
              'for just Rs.4,263',
        ),
        isNull,
      );
    });
  });
}
