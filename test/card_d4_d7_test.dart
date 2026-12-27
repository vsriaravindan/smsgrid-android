/// Four defects found by probing the owner's real backup, each one measured before
/// it was fixed. They are the same class of bug as D1–D3 — a number on screen that
/// does not describe the owner's money — so they are pinned the same way: the
/// failing message verbatim, and the arithmetic that was wrong because of it.
///
///  * **D4** — a card the owner does not have, holding another bank's debt.
///    Every 7683 message in the corpus is a Kotak *debit* purchase (78 of them,
///    "Kotak Credit Card" appears in none). But msg 688, an IDFC statement
///    delivered by Kotak, was stored under `kotak|7683`, and its ₹6,940.16 is the
///    same November statement msg 693 states for `idfc|0798`. The tile put ₹6,940.16
///    of debt on a card that does not exist, and counted it twice.
///    `_applyV13` could not repair it because it only ever looks at rows with no
///    number, and a mis-filed row has one.
///  * **D5** — a debit-card purchase booked as a credit-card repayment. The merchant
///    is called "Freecharge Payment Techno", and `_cardPaidRe` matches `\bpayment\b`
///    anywhere in the body. Three of them, ₹6,028.32, all invisible on both screens:
///    `cash_flow = 0` so Money skipped them, and they sat on a card as money repaid.
///  * **D6** — a payment that failed credited as a repayment, ₹2,000. Its successful
///    twin is in the same corpus, so the sentence is the only thing that differs.
///  * **D7** — restore and a fresh ingest disagreed about the same corpus:
///    ₹69,748.55 against ₹62,808.39 for the same 3,265 messages. Both paths are what
///    the owner gets (the restore today, the re-ingest after an upgrade), so they
///    must produce the same tiles.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

int _seq = 0;
late RulesEngine engine;

Future<Store> freshStore() async {
  final String path =
      '${Directory.systemTemp.path}/d4_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final Store store = await Store.open(path: path);
  addTearDown(() async {
    await store.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  });
  return store;
}

/// Ingest one message the way the phone does, so the writes under test are the
/// shipped writer's, not rows assembled by the test.
Future<void> add(Store store, String sender, String body, int at, {String? id}) async {
  await store.ingest(
    externalId: id ?? 'd4_${body.hashCode}_$at',
    sender: sender,
    body: body,
    receivedAt: at,
    engine: engine,
  );
}

double outstandingOf(Map<String, Object?> row) =>
    ((row['due_amount'] as num?)?.toDouble() ?? 0) -
    ((row['paid'] as num?)?.toDouble() ?? 0);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  // -------------------------------------------------------------------------
  // D5 — a debit-card spend is never a credit-card repayment
  // -------------------------------------------------------------------------
  group('D5: a debit-card purchase is spending, not a repayment', () {
    test('the Freecharge debit spend the merchant name mis-filed', () {
      // Verbatim, msg 2213. "Payment" is in the merchant's name and nowhere else.
      const String body = 'Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge '
          'Payment Techno on 15/07/2026. Avl bal Rs.90.20 '
          'Not you?Tap https://kotak.com/KBANKT/Fraud';
      expect(paymentOf(body, nowMs: 0), isNull,
          reason: 'a debit-card spend is not a repayment of a credit-card bill');
      // The card it names is still read correctly — this is about the kind of
      // movement, not about who the card is.
      expect(cardOf(body)?.key, 'kotak|7683');
    });

    test('the same shape at a merchant without "Payment" in its name', () {
      // Already correct before the fix; pinned so the two cannot drift apart.
      const String body = 'Rs.291.00 spent via Kotak Debit Card XX7683 at GYFTR on '
          '15/07/2026. Avl bal Rs.2,099.64';
      expect(paymentOf(body, nowMs: 0), isNull);
    });

    test('a genuine credit-card repayment is still read as one', () {
      // The guard must not swallow the message it sits beside.
      const String body = 'Payment of Rs 2,000.00 has been received on your ICICI Bank '
          'Credit Card XX5005 through Bharat Bill Pay';
      final PaymentNotice? p = paymentOf(body, nowMs: 0);
      expect(p?.amount, 2000.0);
      expect(p?.card.key, 'icici|5005');
    });

    test('a debit-card message that also names a credit card is not skipped', () {
      // "debited from A/c XX4321 towards credit card payment" is a real repayment
      // that happens to name both; the guard is "says debit card", not "says card".
      const String body = 'Rs 6,000 debited from A/c XX4321 towards ICICI Credit Card '
          'payment';
      expect(paymentOf(body, nowMs: 0), isNotNull);
    });

    test('the stored row is gone and the money is spend, not repayment', () async {
      final Store store = await freshStore();
      await add(store, 'JM-KOTAK-S',
          'Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge Payment Techno '
          'on 15/07/2026. Avl bal Rs.90.20', 1784084034397);
      final List<Map<String, Object?>> pays =
          await store.db.rawQuery('SELECT * FROM card_payments');
      expect(pays, isEmpty, reason: 'no repayment row for a purchase');
      final List<Map<String, Object?>> txn = await store.db.rawQuery(
          "SELECT kind, cash_flow FROM transactions");
      expect(txn, hasLength(1));
      expect(txn.single['kind'], 'spend');
      // It is a debit card, so it is an account movement and must stay visible.
      expect(txn.single['cash_flow'], 1);
    });
  });

  // -------------------------------------------------------------------------
  // D6 — a payment that failed is not a payment
  // -------------------------------------------------------------------------
  group('D6: a failed payment is not a repayment', () {
    test('the failure notice the owner was sent', () {
      const String body = 'Hi SRI, IDFC FIRST Bank Credit Card bill payment of Rs. 2,000 '
          'did not go through. Try again: https://kotk.in/KOTAKD/IjqEnk T&C -Kotak811';
      expect(paymentOf(body, nowMs: 0), isNull,
          reason: 'money that never moved cannot reduce what is owed');
    });

    test('its successful twin is still a repayment', () {
      const String body = 'Hi SRI, IDFC FIRST Bank Credit Card bill payment of Rs. 2,000 '
          'was successful! T&C -Kotak811';
      final PaymentNotice? p = paymentOf(body, nowMs: 0);
      expect(p?.amount, 2000.0);
      expect(p?.card.issuer, 'idfc');
    });

    test('every failure wording a bank uses is refused', () {
      for (final String word in <String>[
        'did not go through',
        'failed',
        'was declined',
        'unsuccessful',
        'could not be processed',
        'has been cancelled',
      ]) {
        final String body = 'Hi SRI, ICICI Credit card bill payment of Rs. 2,000 '
            '$word. Try again';
        expect(paymentOf(body, nowMs: 0), isNull, reason: word);
      }
    });

    test('a declined purchase is not a repayment either', () {
      const String body = 'Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge '
          'Payment Techno was declined due to insufficient balance';
      expect(paymentOf(body, nowMs: 0), isNull);
    });

    test('the stored row and its transaction row are both gone', () async {
      final Store store = await freshStore();
      await add(store, 'JM-KOTAK-S',
          'Hi SRI, IDFC FIRST Bank Credit Card bill payment of Rs. 2,000 did not go '
          'through. Try again: https://kotk.in/KOTAKD/IjqEnk T&C -Kotak811', 1795000000000);
      expect(await store.db.rawQuery('SELECT * FROM card_payments'), isEmpty);
      // Money's breakdown reads `transactions`, so a phantom card_payment there is
      // the same lie in a second place.
      expect(
          await store.db
              .rawQuery("SELECT * FROM transactions WHERE kind = 'card_payment'"),
          isEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // D4 — a stored row's issuer must agree with its own message
  // -------------------------------------------------------------------------
  group('D4: a card row belongs to the issuer its own message names', () {
    test('an IDFC statement stored under Kotak moves, and is not counted twice',
        () async {
      final Store store = await freshStore();
      // The owner's real shape: IDFC's own statement for 0798 (msg 693), and the
      // same ₹6,940.16 delivered by Kotak's relayer (msg 688) which an older
      // `cardOf` filed as Kotak's own card. Built directly so the repair is what is
      // under test, not today's writer.
      const String relay =
          'Bill of INR 6940.16 for IDFC FIRST Bank Credit Card has been generated. '
          'Pay 3 days before 16-Nov-2026 to avoid late charges. Use the Kotak Bank App';
      const String own =
          'Hi SRI, IDFC FIRST Bank Credit Card bill ready for credit card 0798. '
          'Total due Rs. 6,940.16 by 16-11-2026. Pay now';
      final int ownMsg = await store.db.insert('messages', <String, Object?>{
        'external_id': 'idfc_own',
        'thread_id': 1,
        'sender': 'VM-IDFCB-T',
        'body': own,
        'received_at': 1795000100000,
        'category': 'transaction',
        'created_at': 1795000100000,
      });
      final int relayMsg = await store.db.insert('messages', <String, Object?>{
        'external_id': 'kotak_relay',
        'thread_id': 1,
        'sender': 'JM-KOTAK-S',
        'body': relay,
        'received_at': 1795000200000,
        'category': 'transaction',
        'created_at': 1795000200000,
      });
      final int idfc = await store.db.insert('cards', <String, Object?>{
        'issuer': 'idfc',
        'last4': '0798',
        'created_at': 1795000000000,
      });
      final int kotak = await store.db.insert('cards', <String, Object?>{
        'issuer': 'kotak',
        'last4': '7683',
        'created_at': 1795000200000,
      });
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': idfc,
        'cycle_key': '2026-11',
        'due_amount': 6940.16,
        'statement_at': 1795000100000,
        'message_id': ownMsg,
        'updated_at': 1795000100000,
      });
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': kotak,
        'cycle_key': '2026-11',
        'due_amount': 6940.16,
        'statement_at': 1795000200000,
        'message_id': relayMsg,
        'updated_at': 1795000200000,
      });

      await store.repairNumberlessCards();

      final List<Map<String, Object?>> cards =
          await store.db.rawQuery('SELECT issuer, last4 FROM cards');
      expect(cards, hasLength(1),
          reason: 'one card, not a phantom Kotak one beside it: $cards');
      expect(cards.single['issuer'], 'idfc');
      expect(cards.single['last4'], '0798');

      final List<Map<String, Object?>> bills =
          await store.db.rawQuery('SELECT due_amount FROM card_bills');
      expect(bills, hasLength(1), reason: 'one statement, one row: $bills');
      expect((bills.single['due_amount']! as num).toDouble(), 6940.16);
      // The tile, not just the row: ₹6,940.16 once, under IDFC.
      final double total = (await store.cardCycles()).fold<double>(
          0,
          (double a, Map<String, Object?> r) =>
              a + (outstandingOf(r) > 0 ? outstandingOf(r) : 0));
      expect(total, closeTo(6940.16, 0.005));
    });

    test('a genuine Kotak credit card is not deleted by the repair', () async {
      // The rule is per row against its own message. A real Kotak card must survive
      // even when the same run is repairing an IDFC statement mis-filed as Kotak.
      final Store store = await freshStore();
      await add(store, 'JM-KOTAK-S',
          'Hi SRI, Kotak Credit Card bill ready for credit card 4455. Total due '
          'Rs. 12,000.00 by 20-11-2026. Pay now',
          1795000300000, id: 'kotak_real');
      await add(store, 'VM-IDFCB-T',
          'Hi SRI, IDFC FIRST Bank Credit Card bill ready for credit card 0798. '
          'Total due Rs. 8,010.48 by 16-12-2026. Pay now',
          1795000400000, id: 'idfc_real');
      await store.repairNumberlessCards();

      final List<Map<String, Object?>> cards =
          await store.db.rawQuery('SELECT issuer, last4 FROM cards ORDER BY issuer');
      expect(
          cards.map((Map<String, Object?> c) => '${c['issuer']}|${c['last4']}').toList(),
          <String>['idfc|0798', 'kotak|4455'],
          reason: 'a real Kotak card is legitimate and must be kept');
    });

    test('a debit-card spend stored before the rule changed is counted by Money',
        () async {
      // The old rule had no debit-card branch: `_maskedTailRe` saw `XX7683` and
      // called the message card-side, so the row was stored `cash_flow = 0`. Every
      // Money total reads that column, so ₹2,000 of real account spending sat on no
      // hero and no passbook until the next full re-ingest. Measured on the owner's
      // backup: 39 such rows, ₹53,322.89.
      final Store store = await freshStore();
      await add(store, 'JM-KOTAK-S',
          'Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge Payment Techno '
          'on 15/07/2026. Avl bal Rs.90.20',
          1784084034397);
      // What the older build stored.
      await store.db.update('transactions', <String, Object?>{'cash_flow': 0});
      expect(((await store.ledgerSummary())['cash_net']! as num).toDouble(), 0.0,
          reason: 'the row is not counted at all before the repair');

      await store.repairNumberlessCards();

      final List<Map<String, Object?>> txn =
          await store.db.rawQuery('SELECT kind, cash_flow FROM transactions');
      expect(txn.single['kind'], 'spend');
      expect(txn.single['cash_flow'], 1);
      expect(((await store.ledgerSummary())['cash_net']! as num).toDouble(),
          closeTo(-2009.44, 0.005),
          reason: 'money left the bank, so the hero must show it');
    });

    test('a hand-written row with no message is left alone', () async {
      final Store store = await freshStore();
      await store.db.insert('transactions', <String, Object?>{
        'message_id': 999999,
        'kind': 'spend',
        'amount': 500.0,
        'direction': 'debit',
        'cash_flow': 0,
        'occurred_at': 1795000000000,
      });
      await store.repairNumberlessCards();
      final List<Map<String, Object?>> txn =
          await store.db.rawQuery('SELECT cash_flow FROM transactions');
      expect(txn.single['cash_flow'], 0,
          reason: 'no message to judge it against, so it is not repaired');
    });

    test('the repair does nothing on a second run', () async {
      final Store store = await freshStore();
      await add(store, 'VM-IDFCB-T',
          'Hi SRI, IDFC FIRST Bank Credit Card bill ready for credit card 0798. '
          'Total due Rs. 6,940.16 by 16-11-2026. Pay now',
          1795000500000, id: 'idfc_once');
      await store.db.update('cards', <String, Object?>{'issuer': 'kotak', 'last4': '7683'},
          where: 'issuer = \'idfc\'');
      await store.repairNumberlessCards();
      final List<Map<String, Object?>> first =
          await store.db.rawQuery('SELECT * FROM cards ORDER BY id');
      final List<Map<String, Object?>> billsFirst =
          await store.db.rawQuery('SELECT * FROM card_bills ORDER BY id');
      await store.repairNumberlessCards();
      final List<Map<String, Object?>> second =
          await store.db.rawQuery('SELECT * FROM cards ORDER BY id');
      final List<Map<String, Object?>> billsSecond =
          await store.db.rawQuery('SELECT * FROM card_bills ORDER BY id');
      expect(second, first);
      expect(billsSecond, billsFirst);
    });
  });

  // -------------------------------------------------------------------------
  // D7 — restore and a fresh ingest describe the same corpus the same way
  // -------------------------------------------------------------------------
  group('D7: the two paths agree about the owner\'s corpus', () {
    test('every tile matches, not just the total', timeout: const Timeout(Duration(minutes: 2)), () async {
      final File corpus = File(kCorpusPath);
      if (!corpus.existsSync()) {
        markTestSkipped('corpus not present at $kCorpusPath');
        return;
      }
      final Map<String, dynamic> payload =
          jsonDecode(corpus.readAsStringSync()) as Map<String, dynamic>;

      final Store restored = await freshStore();
      await restored.restorePayload(payload, replaceAll: true);

      final Store fresh = await freshStore();
      for (final dynamic raw
          in (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>) {
        final Map<String, dynamic> m = raw as Map<String, dynamic>;
        await fresh.ingest(
          externalId: 'f_${m['id']}',
          sender: (m['sender'] ?? '') as String,
          body: (m['body'] ?? '') as String,
          receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
          direction: (m['direction'] ?? 'in') as String,
          read: ((m['read'] as num?) ?? 0) != 0,
          engine: engine,
        );
      }

      List<String> tiles(Store s, List<Map<String, Object?>> cycles) => <String>[
            for (final Map<String, Object?> r in cycles)
              if (outstandingOf(r) > 0.005)
                '${r['issuer']}|${r['last4']}|${r['cycle_key']}|'
                    '${(r['due_amount'] as num?)?.toDouble()}|'
                    '${(r['paid'] as num?)?.toDouble()}|'
                    '${outstandingOf(r).toStringAsFixed(2)}',
          ]..sort();

      final List<Map<String, Object?>> a = await restored.cardCycles();
      final List<Map<String, Object?>> b = await fresh.cardCycles();
      expect(tiles(restored, a), tiles(fresh, b),
          reason: 'restore and a fresh ingest must draw the same tiles');

      double total(List<Map<String, Object?>> rows) => rows.fold<double>(
            0,
            (double acc, Map<String, Object?> r) =>
                acc + (outstandingOf(r) > 0 ? outstandingOf(r) : 0),
          );
      expect(total(a), closeTo(62808.39, 0.05));
      expect(total(b), closeTo(total(a), 0.005));

      // `card_payments` must land on the same rows too: the split between a card
      // and a numberless row decides which repayments a tile can carry, so a
      // different split is a different answer for the same corpus.
      Future<List<String>> paySplit(Store s) async => <String>[
            for (final Map<String, Object?> r in await s.db.rawQuery('''
              SELECT c.issuer AS issuer, COALESCE(c.last4, '') AS last4,
                     COUNT(*) AS n, ROUND(SUM(p.amount), 2) AS total
                FROM card_payments p JOIN cards c ON c.id = p.card_id
               GROUP BY c.issuer, COALESCE(c.last4, '')
            '''))
              '${r['issuer']}|${r['last4']}|${r['n']}|${r['total']}',
          ]..sort();
      expect(await paySplit(restored), await paySplit(fresh),
          reason: 'one repayment, one card row, on both paths');

      // And the money no tile can carry is the same amount on both paths.
      final ({int count, double total})? ra = await restored.unattributedPayments();
      final ({int count, double total})? rb = await fresh.unattributedPayments();
      expect(rb?.count, ra?.count);
      expect(rb?.total, closeTo(ra?.total ?? 0, 0.005));

      // Money is the other screen that reads rows written by the parser, so the two
      // paths must agree there too — a stored `cash_flow` was the second half of
      // D7: 39 debit-card spends worth ₹53,322.89 sat `cash_flow = 0`, and 8 rows
      // mined from advertising (plus one ₹1,997,000,000 body no bank sent) existed
      // only on the restore.
      final Map<String, Object?> sa = await restored.ledgerSummary();
      final Map<String, Object?> sb = await fresh.ledgerSummary();
      for (final String key in <String>[
        'debit',
        'credit',
        'card_payments',
        'loan_payments',
        'withdrawals',
        'cash_net',
        'count',
      ]) {
        expect((sb[key]! as num).toDouble(), closeTo((sa[key]! as num).toDouble(), 0.005),
            reason: 'Money\'s $key differs between a restore and a fresh ingest');
      }
    });
  });
}
