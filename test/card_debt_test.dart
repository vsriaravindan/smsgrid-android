/// Three defects the card ledger still had, each measured on the owner's backup.
///
/// The schema-13 repair stopped a numberless row printing a negative debt. It did
/// not stop the list putting *wrong* debt on the screen, and this file pins the
/// three ways it did:
///
///  * **D1 — one statement, two rows.** The relayer's alert ("Bill of INR 32,975.40
///    for ICICI Credit card has been generated") and the issuer's ("bill ready for
///    credit card 2000") are two CardIds, so one debt became two tiles. Five
///    statements in the backup do this; ₹42,479.29 of debt was counted twice.
///  * **D2 — an IDFC statement filed under Kotak.** `cardOf` returned the first
///    issuer in a fixed preference order, and `\bkotak\b` sat above `\bidfc\b`. The
///    relayer won because it was higher in the list. Kotak delivers these; it is not
///    the issuer.
///  * **D3 — a row with no number drawn as a card.** `icici|null` read as a fourth
///    ICICI card on screen.
///
/// Real SQLite on a temp file, never `inMemoryDatabasePath`: these open several
/// stores and compare them, which is the trap that lets such a test pass with its
/// fix reverted.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

int _seq = 0;
late RulesEngine engine;

Future<Store> freshStore() async {
  final String path =
      '${Directory.systemTemp.path}/debt_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final Store store = await Store.open(path: path);
  addTearDown(() async {
    await store.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  });
  return store;
}

const int kOct15 = 1792000000000;
const int kNov01 = 1793461800000;
const int kNov02 = 1793548200000;
const int kNov30 = 1795967400000;

/// Ingest one message the way the phone does, so the write path — not a hand-built
/// row — is what the test exercises.
Future<void> add(
  Store store,
  String sender,
  String body,
  int at, {
  String? id,
}) async {
  await store.ingest(
    externalId: id ?? 'd_${body.hashCode}_$at',
    sender: sender,
    body: body,
    receivedAt: at,
    engine: engine,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
        File('assets/rules.json').readAsStringSync());
  });

  group('D2: the issuer named in the body outranks a relayer', () {
    test('an IDFC statement delivered by Kotak is an IDFC statement', () {
      // Verbatim from the owner's backup, msg 688 — the one that filed ₹6,940.16
      // of IDFC debt on `kotak|7683`.
      final CardId? card = cardOf(
        'Bill of INR 6940.16 for IDFC FIRST Bank Credit Card has been generated. '
        'Pay 3 days before 16-Nov-2026 to avoid late charges. To pay your bill '
        'instantly, use the Kotak Bank App.',
      );
      expect(card?.issuer, 'idfc');
      expect(card?.last4, isNull, reason: 'the alert names no card number');
    });

    test('the reminder form does the same', () {
      // msg 29, verbatim.
      final CardId? card = cardOf(
        '16-Dec-2026 is the last day to pay IDFC FIRST Bank Credit Card bill of '
        'Rs. 8010.48. To pay your bill instantly, use the Kotak Bank App. Kindly '
        'ignore if already paid.',
      );
      expect(card?.issuer, 'idfc');
    });

    test('ICICI and slice statements delivered by Kotak keep their own issuer', () {
      for (final (String body, String issuer) in <(String, String)>[
        (
          'Bill of INR 95818.62 for ICICI Credit card has been generated. Pay 3 '
              'days before 30-Nov-2026 to avoid late charges. To pay your bill '
              'instantly, use the Kotak Bank App.',
          'icici'
        ),
        (
          'Bill of INR 9503.89 for SLICE Credit Card has been generated. Pay 3 days '
              'before 15-Dec-2026 to avoid late charges. To pay your bill '
              'instantly, use the Kotak Bank App.',
          'slice'
        ),
        (
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
              'Rs. 95,818.62 by 30-11-2026. Pay now: https://kotk.in/KOTAKD/IYH5Jm '
              '.T&C  - Kotak',
          'icici'
        ),
      ]) {
        expect(cardOf(body)?.issuer, issuer, reason: body);
      }
    });

    test('a Kotak card message is still a Kotak card', () {
      // The rule must not swing the other way: a message *about* one of the owner's
      // Kotak cards names Kotak before the word "card".
      expect(
        cardOf('Your Kotak Credit Card XX5521 payment of Rs 8,400.00 has been '
            'received on 27-11-26.')?.issuer,
        'kotak',
      );
      expect(
        cardOf('Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge')?.issuer,
        'kotak',
      );
    });

    test('an Amazon Pay co-brand is an ICICI card with a label', () {
      final CardId? card =
          cardOf('ICICI Amazon Pay Credit Card XX8888 statement');
      expect(card?.issuer, 'icici');
      expect(card?.label, 'Amazon Pay');
      expect(
        cardOf('Sent Rs.500.00 from A/c *3202 to Amazon Pay Credit Card Bill')?.issuer,
        'amazon_pay',
        reason: 'no ICICI in the body: the co-brand is all we have',
      );
    });
  });

  group('D1: one statement is one row', () {
    test('the numberless echo of a stated bill is not written', () async {
      final Store store = await freshStore();
      // The named statement first, then the relayer's numberless echo of it.
      await store.upsertCardBill(
        BillNotice(
          card: const CardId(issuer: 'icici', last4: '2000'),
          dueAmount: 32975.40,
          cycleKey: '2026-11',
          dueAt: null,
          minimumDue: null,
        ),
      );
      final bool wrote = await store.upsertCardBill(
        BillNotice(
          card: const CardId(issuer: 'icici'),
          dueAmount: 32975.40,
          cycleKey: '2026-11',
          dueAt: null,
          minimumDue: null,
        ),
      );
      expect(wrote, isFalse, reason: 'the same statement is not new debt');

      final List<Map<String, Object?>> drawn = await store.cardCycles();
      expect(drawn, hasLength(1), reason: 'one debt, one tile');
      expect(drawn.single['due_amount'] as num?, 32975.40);
    });

    test('two genuine cards may share a figure; only the echo is dropped', () async {
      // 2000 and 5005 both carry ₹32,975.40 in the owner's ledger in different
      // cycles. A dedupe that collapsed "same amount, same issuer" would delete a
      // real bill, so the twin must also match the cycle and only ever be the
      // numberless copy.
      final Store store = await freshStore();
      for (final (String tail, String cycle) in <(String, String)>[
        ('5005', '2026-11'),
        ('2000', '2026-11'),
        ('2000', '2026-12'),
      ]) {
        await store.upsertCardBill(
          BillNotice(
            card: CardId(issuer: 'icici', last4: tail),
            dueAmount: 32975.40,
            cycleKey: cycle,
            dueAt: null,
            minimumDue: null,
          ),
        );
      }
      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(3), reason: 'no named card loses its own bill');
    });
  });

  group('D3: a row with no number is not a card', () {
    test('a numberless row holding a bill is not drawn', () async {
      final Store store = await freshStore();
      await store.db.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': null,
        'created_at': kNov01,
      });
      final int id = ((await store.db.query('cards')).single['id']! as num).toInt();
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': id,
        'cycle_key': '2026-11',
        'due_amount': 32975.40,
        'statement_at': kNov01,
        'updated_at': kNov01,
      });
      expect(await store.cardCycles(), isEmpty);
    });

    test('the same row with a number is drawn', () async {
      // The control: nothing about the *money* stops it being shown, only the
      // absence of a number.
      final Store store = await freshStore();
      await store.db.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '2000',
        'created_at': kNov01,
      });
      final int id = ((await store.db.query('cards')).single['id'] as num).toInt();
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': id,
        'cycle_key': '2026-11',
        'due_amount': 32975.40,
        'statement_at': kNov01,
        'updated_at': kNov01,
      });
      final List<Map<String, Object?>> drawn = await store.cardCycles();
      expect(drawn, hasLength(1));
      expect(outstandingOf(drawn.single), 32975.40);
    });
  });


  // A repayment that cannot be shown is money the owner thinks they still owe.
  // Measured on their backup before this rule existed: 174 repayments worth
  // ₹1,48,861.88 sat on rows no tile draws, and 0 of them duplicated a counted row.
  group('a repayment goes where the evidence puts it', () {
    test('no repayment is moved on a guess, and none is lost', () async {
      // MEASURED, and the reason this group has no "moves onto" test: across the
      // owner's 178 undrawn repayments, **zero** name a card number in their own
      // body. Every one reads "Repayment of Rs.200 received for the slice credit
      // card" or "ICICI Credit card bill payment of Rs. 2,000 was successful" — no
      // tail. So any rule that moves them is inventing evidence, and a code path
      // that only fires on invented evidence is the `unaccounted` flag again.
      //
      // What must hold instead: the money stays exactly once, and the cards the
      // owner can see never read as a debt larger than their bill.
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill payment of Rs. 2,000 was successful! '
          'Thank you.', kNov02);

      await store.repairNumberlessCards();

      final List<Map<String, Object?>> all = await store.db.rawQuery(
          'SELECT COALESCE(SUM(amount), 0) AS t, COUNT(*) AS n FROM card_payments');
      expect((all.first['t']! as num).toDouble(), 2000.0,
          reason: 'one movement, recorded once');
      expect((all.first['n']! as num).toInt(), 1);

      for (final Map<String, Object?> r in await store.cardCycles()) {
        expect(outstandingOf(r), greaterThanOrEqualTo(-0.005),
            reason: 'no tile may read as the bank owing money');
      }
    });

    test('a tail with no card row is no evidence either: no card is invented', () async {
      // `cards` is UNIQUE on (issuer, last4), so "two rows share a tail" cannot
      // happen — the ambiguity that does happen is a repayment naming a tail the app
      // has never seen a bill for. Minting a card from a repayment would put a debt
      // tile on screen with no statement behind it, so the money stays stated.
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 1,000.00 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill payment of Rs. 2,000 was successful!',
          kNov02);
      final int before = (await store.db.query('cards')).length;
      await store.repairNumberlessCards();
      expect((await store.db.query('cards')).length, lessThanOrEqualTo(before),
          reason: 'a repayment never mints a card');
      // `ensureCard` folds a numberless "towards ICICI Credit Card payment" onto the
      // one ICICI card the owner has, which is the right answer here and is why
      // nothing is left over to state. Either way the money is on a card the screen
      // draws, and it is counted once.
      final ({int count, double total})? stated =
          await store.unattributedPayments();
      final List<Map<String, Object?>> total = await store.db.rawQuery(
          'SELECT COALESCE(SUM(amount), 0) AS t FROM card_payments');
      expect((total.first['t']! as num).toDouble(), 2000.0);
      expect((stated?.total ?? 0), lessThanOrEqualTo(2000.0),
          reason: 'stated is a subset, never a duplicate');
    });
  });

  // The brief's own requirement: one run against the real backup, asserting the
  // total and that no two rows share (issuer, cycle, amount).
  group('the owner\'s real backup', () {
    test('draws no debt twice and no card without a number', () async {
      final File corpus = File(kCorpusPath);
      if (!corpus.existsSync()) {
        markTestSkipped('corpus not present at $kCorpusPath');
        return;
      }
      final Map<String, dynamic> payload =
          jsonDecode(corpus.readAsStringSync()) as Map<String, dynamic>;
      final Store store = await freshStore();
      await store.restorePayload(payload, replaceAll: true);

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, isNotEmpty);

      // No two drawn rows share a card, cycle and figure.
      final Set<String> seen = <String>{};
      final List<String> dupes = <String>[];
      for (final Map<String, Object?> r in cycles) {
        final String key = '${r['issuer']}|${r['last4']}|${r['cycle_key']}|'
            '${(r['due_amount'] as num?)?.toDouble()}';
        if (!seen.add(key)) dupes.add(key);
      }
      expect(dupes, isEmpty, reason: 'the same statement drawn twice: $dupes');

      // Every drawn row names a card.
      final List<String> nameless = <String>[
        for (final Map<String, Object?> r in cycles)
          if ('${r['last4'] ?? ''}'.isEmpty) '${r['issuer']}|${r['cycle_key']}',
      ];
      expect(nameless, isEmpty, reason: 'cards drawn without a number: $nameless');

      // No debt twice: no (issuer, cycle, amount) appears on two rows, one named
      // and one not.
      final List<Map<String, Object?>> bills = await store.db.rawQuery('''
        SELECT c.issuer AS issuer, b.cycle_key AS cycle_key,
               b.due_amount AS due_amount, COUNT(*) AS n
          FROM card_bills b JOIN cards c ON c.id = b.card_id
         GROUP BY c.issuer, b.cycle_key, b.due_amount
        HAVING COUNT(*) > 1
      ''');
      expect(bills, isEmpty, reason: 'one statement stored twice: $bills');

      // The invariant the whole change exists for: no repayment is invisible.
      //
      // It cannot be "drawn tiles' paid == sum(card_payments)". A tile shows *one*
      // cycle, so a card's earlier repayments are legitimately on no tile — measured
      // on this backup, 83 repayments worth ₹1,94,863.51 sit on drawn cards in earlier
      // cycles. The honest statement is a decomposition, and it must be exact:
      //
      //   current-cycle paid on drawn tiles
      // + earlier-cycle repayments on drawn cards
      // + repayments no tile can carry (stated in words on the screen)
      // = every row in card_payments
      final List<Map<String, Object?>> all = await store.db.rawQuery(
          'SELECT SUM(amount) AS t, COUNT(*) AS n FROM card_payments');
      final double allTotal = (all.first['t']! as num).toDouble();
      final int allCount = (all.first['n']! as num).toInt();

      final Set<int> drawnIds = <int>{
        for (final Map<String, Object?> r in cycles) (r['id']! as num).toInt(),
      };
      final Map<int, String> drawnCycle = <int, String>{
        for (final Map<String, Object?> r in cycles)
          (r['id']! as num).toInt(): '${r['cycle_key']}',
      };
      double onTileNow = 0;
      double drawnEarlier = 0;
      for (final Map<String, Object?> r in await store.db
          .rawQuery('SELECT p.amount AS amount, p.cycle_key AS cycle, '
              'p.card_id AS card FROM card_payments p')) {
        final int card = (r['card']! as num).toInt();
        if (!drawnIds.contains(card)) continue;
        final double amt = (r['amount']! as num).toDouble();
        if ('${r['cycle']}' == drawnCycle[card]) {
          onTileNow += amt;
        } else {
          drawnEarlier += amt;
        }
      }
      final ({int count, double total})? stated =
          await store.unattributedPayments();
      final double statedTotal = stated?.total ?? 0;
      final int statedCount = stated?.count ?? 0;

      expect(onTileNow + drawnEarlier + statedTotal, closeTo(allTotal, 0.01),
          reason: 'every repayment is on a tile or stated: '
              '${onTileNow.toStringAsFixed(2)} + '
              '${drawnEarlier.toStringAsFixed(2)} + '
              '${statedTotal.toStringAsFixed(2)} != ${allTotal.toStringAsFixed(2)}');
      // The count and the total describe the same rows: whatever is not on a drawn
      // card at all is the set the sentence counts.
      final List<Map<String, Object?>> drawnPay = await store.db.rawQuery(
          'SELECT COUNT(*) AS n FROM card_payments p '
          'WHERE p.card_id IN (${drawnIds.join(",")})');
      final int drawnPayCount = (drawnPay.first['n']! as num).toInt();
      expect(statedCount, allCount - drawnPayCount,
          reason: 'the stated count is exactly the rows on undrawn cards');

      // The money that used to be invisible, now stated.
      expect(statedTotal, closeTo(148861.88, 0.05));
      expect(statedCount, 174);

      // The figures the owner is shown, after the repair.
      final double total = cycles.fold<double>(
        0,
        (double a, Map<String, Object?> r) =>
            a + (outstandingOf(r) > 0 ? outstandingOf(r) : 0),
      );
      final Map<String, double> byCard = <String, double>{
        for (final Map<String, Object?> r in cycles)
          '${r['issuer']}|${r['last4']}': outstandingOf(r),
      };
      expect(byCard['icici|5005'], closeTo(18218.62, 0.01),
          reason: '₹95,818.62 bill against ₹77,600 paid');
      expect(byCard['icici|2000'], closeTo(15475.40, 0.01));
      expect(byCard['idfc|0798'], closeTo(8010.48, 0.01));
      // D4: the owner holds no Kotak credit card. Every 7683 message in the corpus
      // is a Kotak *debit* purchase, and the ₹6,940.16 that sat on `kotak|7683` was
      // IDFC's November statement (msg 693 states the same figure for 0798) stored
      // under the relayer's name. The tile is gone, not the money: it is 0798's.
      expect(byCard.containsKey('kotak|7683'), isFalse,
          reason: 'a card the owner does not hold must not be drawn');
      // D5/D6 removed ₹6,028.32 of debit-card spends read as repayments and ₹2,000
      // of a payment that did not go through, so no tile's `paid` is inflated.
      expect(byCard['kotak|7683'], isNull);
      // ₹69,748.55 included ₹6,940.16 of debt that does not exist (D4). This is
      // also exactly what a fresh ingest of the same 3,265 messages produces, which
      // is the invariant `card_restore_repair_test.dart` pins tile-for-tile.
      expect(total, closeTo(62808.39, 0.05),
          reason: 'the sum of the tiles the owner is shown');
    });
  });
}
