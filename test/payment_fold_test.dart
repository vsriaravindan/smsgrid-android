/// QA round three: the payment fold, the dedupe key, and the sweep that paid for
/// both.
///
/// The shape of the bug was a disagreement between two things that were supposed
/// to agree. `recordCardPayment` decided, correctly, that two equal payments with
/// different running balances were two real movements — and then inserted the
/// second row under a `dedupe_key` built from card + amount + **calendar day**,
/// which was the same key as the first. `UNIQUE(card_id, dedupe_key)` rejected it,
/// and because `ingestMany` is one transaction, the rejection took the whole sweep
/// with it: every message, every code, every reminder. On a phone that means the
/// inbox never fills and no OTP is ever shown, which is data loss, not a bad number
/// on a tile.
///
/// Every test here is on its own temp-file database. `inMemoryDatabasePath` is one
/// shared database per process: the second open inherits the first test's rows, so
/// a "regression test" written on it can pass with the bug restored. That has
/// happened in this repo twice.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

/// A store on a file nobody else has.
///
/// [noBill] omits the statement, which is the fresh-install shape: no card row
/// exists yet with a tail, so `ensureCard` has to resolve the card from the
/// message alone.
Future<Store> fresh({bool withBill = true, int at = 1790000000000}) async {
  final String dir = Directory.systemTemp.createTempSync('w8').path;
  final Store s = await Store.open(path: '$dir/db.sqlite');
  addTearDown(() async {
    await s.close();
    try {
      Directory(dir).deleteSync(recursive: true);
    } catch (_) {}
  });
  if (withBill) {
    await s.ingest(
      externalId: 'bill',
      sender: 'AD-ICICIB',
      body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
          'Due date 25-12-2026.',
      receivedAt: at - 86400000,
      engine: engine,
    );
  }
  return s;
}

/// The bank's own wording for a card-bill payment, which prints the account
/// balance after the money left.
String bankPay(String amount, {String? balance}) =>
    'Rs $amount debited from A/c XX4321 towards ICICI Credit Card payment.'
    '${balance == null ? '' : ' Avl Bal INR $balance.'}';

/// The card issuer confirming receipt of the same money, which prints the card's
/// own limit and never a bank balance.
String cardPay(String amount) =>
    'Payment of Rs $amount received on your ICICI Credit Card XX5005. Thank you.';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  // ---------------------------------------------------------------------------
  // 1. Two genuine equal payments, same day, different balances.
  // ---------------------------------------------------------------------------
  //
  // QA's exact reproduction. Two family members pay ₹10,000 each on a ₹20,000 bill
  // the same afternoon. Both are real. The old code threw a UNIQUE constraint here.
  test('two equal payments on one day with different balances are two, and do not throw',
      () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    await s.ingest(
      externalId: 'half_a',
      sender: 'VM-ICICIB',
      body: bankPay('10,000.00', balance: '54,000'),
      receivedAt: at,
      engine: engine,
    );
    // No throw: if this line throws, the sweep below loses everything, which is the
    // bug. `expect` on the rows alone would still fail, but the message would name
    // the wrong cause.
    await s.ingest(
      externalId: 'half_b',
      sender: 'VM-ICICIB',
      body: bankPay('10,000.00', balance: '44,000'),
      receivedAt: at + 7200000,
      engine: engine,
    );

    final List<Map<String, Object?>> pays = await s.db.query('card_payments');
    expect(pays, hasLength(2), reason: 'two real payments, two rows');
    expect(
      pays.fold<double>(
          0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble()),
      20000.0,
      reason: 'the bill is settled, not half settled',
    );

    final Map<String, Object?> ledger = await s.ledgerSummary();
    expect((ledger['card_payments'] as num).toDouble(), 20000.0);
    expect((ledger['cash_net'] as num).toDouble(), -20000.0);
  });

  // ---------------------------------------------------------------------------
  // 2. One payment announced at 23:50 and confirmed at 07:00 — nine hours apart,
  //    same balance — is one movement. This is the case the six-hour window broke.
  // ---------------------------------------------------------------------------
  test('one payment confirmed nine hours later with the same balance is one row',
      () async {
    final Store s = await fresh();
    final int t1 = DateTime(2026, 12, 10, 23, 50).millisecondsSinceEpoch;

    await s.ingest(
      externalId: 'bank_side',
      sender: 'VM-ICICIB',
      body: bankPay('6,000.00', balance: '44,000'),
      receivedAt: t1,
      engine: engine,
    );
    // 07:00 the next morning: the same balance to the rupee, so the account never
    // moved between these two messages.
    await s.ingest(
      externalId: 'card_side',
      sender: 'AD-ICICIB',
      body: cardPay('6,000.00'),
      receivedAt: t1 + 9 * 3600000,
      engine: engine,
    );

    expect(await s.db.query('card_payments'), hasLength(1),
        reason: 'a nine-hour gap is not evidence of a second payment');
    expect(((await s.ledgerSummary())['card_payments'] as num).toDouble(), 6000.0);
    expect(((await s.ledgerSummary())['cash_net'] as num).toDouble(), -6000.0,
        reason: 'one movement out of the bank');
  });

  // ---------------------------------------------------------------------------
  // 3. No balance anywhere: two *bank* alerts, the documented 24-hour fallback.
  // ---------------------------------------------------------------------------
  test('with no balance line, a re-sent bank alert folds inside 24 hours and not outside',
      () async {
    const int at = 1790000000000;

    Future<int> rowsAfter(int hours) async {
      final Store s = await fresh();
      await s.ingest(
        externalId: 'a',
        sender: 'VM-ICICIB',
        body: bankPay('6,000.00'),
        receivedAt: at,
        engine: engine,
      );
      await s.ingest(
        externalId: 'b',
        sender: 'VM-ICICIB',
        body: bankPay('6,000.00'),
        receivedAt: at + hours * 3600000,
        engine: engine,
      );
      return (await s.db.query('card_payments')).length;
    }

    // Three hours: inside the fallback, so one movement is assumed.
    expect(await rowsAfter(3), 1,
        reason: 'inside the documented 24-hour fallback: treated as one movement');

    // Nine hours: still inside it. This is the distance the old six-hour window
    // could not cover, and with no balance there was nothing else to go on.
    expect(await rowsAfter(9), 1,
        reason: 'the fallback is 24 hours, not six');

    // 25 hours: outside it, so nothing says they are the same and both count.
    // Dropping one would be losing a payment, which is the worse of the two errors.
    expect(await rowsAfter(25), 2,
        reason: 'outside the fallback window with no balance: two payments');
  });

  // ---------------------------------------------------------------------------
  // 3b. The fallback is the last resort of two *bank* alerts. It is not the identity
  //     rule: a confirmation and a debit are one movement at any distance, because
  //     they are the two sides of it. The 24-hour cut booked a payment twice whenever
  //     the bank posted a weekend late, so a ₹6,000 debit whose confirmation came 25
  //     hours later read 12,000 paid and ₹8,000 due on a ₹20,000 bill.
  // ---------------------------------------------------------------------------
  test('a confirmation 25 or 60 hours after the debit is one payment, not two',
      () async {
    // Dated inside the December statement the fixture bills, so the card cycle the
    // payment is filed under is the one `cardCycles()` reports.
    const int at = 1796630400000;

    Future<(int, double, double)> after(int hours) async {
      final Store s = await fresh();
      await s.ingest(
        externalId: 'a',
        sender: 'VM-ICICIB',
        body: bankPay('6,000.00', balance: '44,000'),
        receivedAt: at,
        engine: engine,
      );
      await s.ingest(
        externalId: 'b',
        sender: 'AD-ICICIB',
        body: cardPay('6,000.00'),
        receivedAt: at + hours * 3600000,
        engine: engine,
      );
      final Map<String, Object?> ledger = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;
      return (
        (await s.db.query('card_payments')).length,
        (ledger['card_payments'] as num).toDouble(),
        (card['outstanding'] as num).toDouble(),
      );
    }

    for (final int hours in <int>[6, 23, 24, 25, 60]) {
      final (int rows, double tile, double due) = await after(hours);
      expect(rows, 1, reason: 'gap ${hours}h: one movement, one row');
      expect(tile, 6000.0, reason: 'gap ${hours}h: the card was paid once');
      expect(due, 14000.0, reason: 'gap ${hours}h: ₹20,000 bill less ₹6,000 paid');
    }
  });

  // ---------------------------------------------------------------------------
  // 4. A small refund between two reports of one payment must not split it.
  // ---------------------------------------------------------------------------
  //
  // The old intervening-credit clause matched *any* account-less credit, so a ₹50
  // refund between two announcements of one ₹6,000 payment made the second look
  // like a new movement and the passbook counted 12,000 against one debit. The
  // repeat is nine hours later on purpose: at that distance the old six-hour window
  // could not fold it and the credit clause had to decide.
  test('a fifty-rupee refund between two reports of one payment keeps it one',
      () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    await s.ingest(
      externalId: 'first',
      sender: 'VM-ICICIB',
      body: bankPay('6,000.00', balance: '44,000'),
      receivedAt: at,
      engine: engine,
    );
    await s.ingest(
      externalId: 'refund',
      sender: 'VM-ICICIB',
      body: 'Rs 50.00 credited to your account as a merchant refund. '
          'Avl Bal INR 44,050.',
      receivedAt: at + 3600000,
      engine: engine,
    );
    await s.ingest(
      externalId: 'repeat',
      sender: 'VM-ICICIB',
      body: bankPay('6,000.00', balance: '44,000'),
      receivedAt: at + 9 * 3600000,
      engine: engine,
    );

    expect(await s.db.query('card_payments'), hasLength(1),
        reason: '₹50 did not put ₹6,000 back, so this is the same movement twice');
    expect(((await s.ledgerSummary())['card_payments'] as num).toDouble(), 6000.0);
  });

  // ---------------------------------------------------------------------------
  // 4b. The same guard must still let a full-size credit separate two payments.
  // ---------------------------------------------------------------------------
  //
  // Without this the previous test could be passing for the wrong reason — a credit
  // test that never fires looks exactly like one that fires only when it should.
  test('a credit of the payment amount in between does separate two payments',
      () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    for (final (String id, int hours, String body) in <(String, int, String)>[
      ('p1', 0, bankPay('6,000.00', balance: '44,000')),
      ('refund', 2,
          'Rs 6,000.00 credited to your account as a merchant refund. '
              'Avl Bal INR 50,000.'),
      ('p2', 4, bankPay('6,000.00', balance: '44,000')),
    ]) {
      await s.ingest(
        externalId: id,
        sender: 'VM-ICICIB',
        body: body,
        receivedAt: at + hours * 3600000,
        engine: engine,
      );
    }

    expect(await s.db.query('card_payments'), hasLength(2),
        reason: '₹6,000 came back and went out again: two movements');
  });

  // ---------------------------------------------------------------------------
  // 5. The batch. This is the item that costs the owner data rather than a number.
  // ---------------------------------------------------------------------------
  test('a batch holding every shape above stores all of it, OTP included', () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    final int inserted = await s.ingestMany(
      <SmsRecord>[
        SmsRecord(
          externalId: 'b1',
          sender: 'VM-ICICIB',
          body: bankPay('10,000.00', balance: '54,000'),
          receivedAt: at,
        ),
        SmsRecord(
          externalId: 'b2',
          sender: 'VM-ICICIB',
          body: bankPay('10,000.00', balance: '44,000'),
          receivedAt: at + 600000,
        ),
        SmsRecord(
          externalId: 'b3',
          sender: 'VM-ICICIB',
          body: bankPay('6,000.00', balance: '38,000'),
          receivedAt: at + 1200000,
        ),
        SmsRecord(
          externalId: 'b4',
          sender: 'VM-ICICIB',
          body: bankPay('6,000.00', balance: '38,000'),
          receivedAt: at + 9 * 3600000,
        ),
        SmsRecord(
          externalId: 'otp',
          sender: 'VM-HDFCBK',
          body: 'Your HDFC net banking OTP is 482913. Valid for 10 minutes. '
              'Do not share.',
          receivedAt: at + 1800000,
        ),
      ],
      engine: engine,
    );

    expect(s.lastIngestFailures, isEmpty, reason: 'nothing in this batch is bad');
    expect(inserted, 5, reason: 'every message stored, not the three before the throw');

    final List<Map<String, Object?>> messages =
        await s.db.query('messages', where: "external_id != ?", whereArgs: <Object?>['bill']);
    expect(messages, hasLength(5));

    // The OTP is the row that actually matters to a person standing at a login
    // screen when the sweep runs.
    final List<Map<String, Object?>> codes = await s.db.query('codes');
    expect(codes, hasLength(1));
    expect(codes.single['code'], '482913');
  });

  // ---------------------------------------------------------------------------
  // 5b. The last line of defence: one bad record must not cost the batch.
  // ---------------------------------------------------------------------------
  //
  // The primary fix is that no record should throw. This proves the guard that
  // keeps a *future* one from taking the sweep with it — and that it reports the
  // loss instead of hiding it.
  test('a record that throws costs only itself, and is reported', () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    // A row that cannot be stored: an amount SQLite will reject as NOT NULL on the
    // message's own required column. Chosen because it is a real failure inside
    // `_ingestInTxn`'s writes rather than something the fold can absorb.
    final Database raw = s.db;
    await raw.execute(
      'CREATE TRIGGER w8_poison BEFORE INSERT ON transactions '
      "WHEN NEW.amount > 90000 BEGIN SELECT RAISE(ABORT, 'poisoned row'); END",
    );

    final int inserted = await s.ingestMany(
      <SmsRecord>[
        SmsRecord(
          externalId: 'ok1',
          sender: 'VM-ICICIB',
          body: bankPay('500.00', balance: '50,000'),
          receivedAt: at,
        ),
        SmsRecord(
          externalId: 'poison',
          sender: 'VM-ICICIB',
          body: bankPay('99,999.00', balance: '1,000'),
          receivedAt: at + 60000,
        ),
        SmsRecord(
          externalId: 'otp',
          sender: 'VM-HDFCBK',
          body: 'Your HDFC OTP is 771199. Valid for 10 minutes.',
          receivedAt: at + 120000,
        ),
      ],
      engine: engine,
    );

    expect(inserted, 2, reason: 'the two good messages survive the poison');
    expect(s.lastIngestFailures, hasLength(1));
    expect(s.lastIngestFailures.single, contains('poison'),
        reason: 'the failure names the message, so it can be looked at');
    // The poison record rolled back to its savepoint: no half-written message row.
    final List<Map<String, Object?>> poison =
        await s.db.query('messages', where: 'external_id = ?', whereArgs: <Object?>['poison']);
    expect(poison, isEmpty, reason: 'a rolled-back record leaves nothing behind');
    expect(await s.db.query('codes'), hasLength(1),
        reason: 'the OTP behind the poison is still stored');
  });

  // ---------------------------------------------------------------------------
  // 6. A new card's statement must not rename an unrelated phantom.
  // ---------------------------------------------------------------------------
  //
  // `ensureCard` used to adopt the oldest numberless row for the issuer, which is
  // not evidence of anything. With two ICICI cards known and one numberless row
  // lying around, a statement for a brand-new XX9999 renamed that phantom, dragged
  // its ₹6,000 payment onto a card that was never paid, and left XX5005 showing its
  // full ₹20,000 due.
  test('a new card statement does not adopt a numberless card of the same issuer',
      () async {
    final Store s = await fresh(withBill: false);
    const int at = 1790000000000;

    // Two real ICICI cards, so a numberless alert has no single obvious owner and
    // mints a phantom row of its own.
    for (final (String id, String tail, String due) in <(String, String, String)>[
      ('bill5005', '5005', '20,000'),
      ('bill2000', '2000', '9,000'),
    ]) {
      await s.ingest(
        externalId: id,
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX$tail total amount due is Rs.$due. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
    }
    await s.ingest(
      externalId: 'vague',
      sender: 'VM-ICICIB',
      body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
          'payment. Avl Bal INR 44,000.',
      receivedAt: at,
      engine: engine,
    );

    final int phantomId = ((await s.db.query(
      'cards',
      where: "issuer = 'icici' AND (last4 IS NULL OR last4 = '')",
    )).single['id']! as num)
        .toInt();

    // Then a statement for a *third* ICICI card, with a tail it has never seen.
    await s.ingest(
      externalId: 'new9999',
      sender: 'AD-ICICIB',
      body: 'Your ICICI Bank Credit Card XX9999 total amount due is Rs.7,000. '
          'Due date 25-12-2026.',
      receivedAt: at + 3600000,
      engine: engine,
    );

    final List<Map<String, Object?>> cards = await s.db.query('cards');
    final Map<String, Object?> phantom =
        cards.firstWhere((Map<String, Object?> c) => (c['id']! as num).toInt() == phantomId);
    expect(phantom['last4'], isNull,
        reason: 'the phantom was not renamed to 9999');

    final Map<String, Object?> nine = cards.firstWhere(
        (Map<String, Object?> c) => c['last4'] == '9999',
        orElse: () => <String, Object?>{});
    expect(nine['id'], isNotNull,
        reason: '9999 got its own card row instead of stealing the phantom');

    // The ₹6,000 payment stays where it was recorded.
    final List<Map<String, Object?>> pays = await s.db.query('card_payments');
    expect(pays, hasLength(1));
    expect((pays.single['card_id']! as num).toInt(), phantomId,
        reason: 'the payment did not move to a card that was never paid');

    final List<Map<String, Object?>> nineCycle = (await s.cardCycles())
        .where((Map<String, Object?> c) => c['last4'] == '9999')
        .toList();
    expect((nineCycle.single['outstanding'] as num).toDouble(), 7000.0,
        reason: '9999 shows its own ₹7,000 due, with no payment against it');
  });

  // ---------------------------------------------------------------------------
  // 6b. Adoption must still work when it *is* evidence: one card for the issuer.
  // ---------------------------------------------------------------------------
  //
  // Without this, "do not guess" could be implemented as "never adopt" and the
  // original defect — one payment counted twice under two card rows — would come
  // back unseen.
  test('a lone numberless card for the issuer is adopted by the tail that names it',
      () async {
    final Store s = await fresh(withBill: false);
    const int at = 1790000000000;

    await s.ingest(
      externalId: 'vague',
      sender: 'VM-ICICIB',
      body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
          'payment. Avl Bal INR 44,000.',
      receivedAt: at,
      engine: engine,
    );
    await s.ingest(
      externalId: 'names_it',
      sender: 'AD-ICICIB',
      body: cardPay('6,000.00'),
      receivedAt: at + 600000,
      engine: engine,
    );

    final List<Map<String, Object?>> cards = await s.db.query('cards');
    expect(cards, hasLength(1), reason: 'one payment, one card');
    expect(cards.single['last4'], '5005', reason: 'the phantom took the verdict tail');
    expect(await s.db.query('card_payments'), hasLength(1));
  });

  // ---------------------------------------------------------------------------
  // 7. The pill boundary: the tile and the list must agree at the exact edge.
  // ---------------------------------------------------------------------------
  //
  // The tile windowed `card_payments.paid_at` while the list it opens windowed
  // `transactions.occurred_at`. A payment with no SMS behind it — one the owner
  // recorded by hand, or one whose message was hidden — has a paid_at and no
  // transaction row at all, so the tile counted it and the list showed nothing.
  test('a payment with no message behind it appears in the tile and the list alike',
      () async {
    final Store s = await fresh();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int edge = now - 30 * 86400000;

    // A real payment that has a message.
    await s.ingest(
      externalId: 'with_sms',
      sender: 'VM-ICICIB',
      body: bankPay('6,000.00', balance: '44,000'),
      receivedAt: edge,
      engine: engine,
    );
    // A payment recorded without one, exactly at the boundary.
    await s.recordCardPayment(
      const PaymentNotice(
        card: CardId(issuer: 'icici', last4: '5005'),
        amount: 2500,
        source: 'card',
      ),
      paidAt: edge,
    );

    final Map<String, Object?> ledger = await s.ledgerSummary(sinceMs: edge);
    final List<Map<String, Object?>> rows =
        await s.transactionsOfKind('card_payment', sinceMs: edge);

    final double tile = (ledger['card_payments'] as num).toDouble();
    final double list = rows.fold<double>(
        0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble());

    expect(tile, 8500.0);
    expect(list, tile,
        reason: 'the list behind a tile must total the tile, at the boundary too');
    expect(rows, hasLength(2), reason: 'one row per movement, not per message');
  });

  // ---------------------------------------------------------------------------
  // 7b. The happy path that used to be wrong even without a fold: one payment seen
  //     from both sides listed ₹12,000 behind a ₹6,000 tile.
  // ---------------------------------------------------------------------------
  test('the Paid to cards list shows the movement once, not both sides of it',
      () async {
    final Store s = await fresh();
    const int at = 1790000000000;

    await s.ingest(
      externalId: 'bank',
      sender: 'VM-ICICIB',
      body: bankPay('6,000.00', balance: '44,000'),
      receivedAt: at,
      engine: engine,
    );
    await s.ingest(
      externalId: 'card',
      sender: 'AD-ICICIB',
      body: cardPay('6,000.00'),
      receivedAt: at + 600000,
      engine: engine,
    );

    expect(await s.db.query('card_payments'), hasLength(1));
    final List<Map<String, Object?>> rows = await s.transactionsOfKind('card_payment');
    expect(rows, hasLength(1), reason: 'one movement, one row');
    expect((rows.single['amount'] as num).toDouble(), 6000.0);
    expect(rows.single['body'], isNotNull,
        reason: 'the row still carries the SMS, so tapping it opens the message');

    final Map<String, Object?> ledger = await s.ledgerSummary();
    expect((ledger['card_payments'] as num).toDouble(), 6000.0,
        reason: 'and it agrees with the tile above it');
  });
}
