/// A numberless card row must not collect two cards' bills and payments.
///
/// The owner holds two ICICI cards (XX5005 Amazon Pay and XX2000 Coral). Every
/// message that says "ICICI Credit card" without a tail used to mint a card, and
/// once two ICICI cards existed each numberless alert minted another — so one
/// `icici|null` row ended up holding ₹97,818.62 of payments against ₹32,975.40 of
/// debt, printed as **−₹64,843.22** ("the bank owes me"), while 5005 read
/// ₹18,218.62 unpaid. Three separate faults produced that:
///
///  1. `ensureCard` minted a numberless row whenever the issuer had more than one
///     card, instead of reusing the numberless row it already had.
///  2. `upsertCardBill` let a numberless restatement overwrite a named card's bill
///     in the same cycle, collapsing 2000's ₹32,975.40 and 5005's ₹95,818.62 into
///     one row whose amount was neither.
///  3. `paymentOf` treated a bill *reminder* ("…is the last day to pay… Kindly
///     ignore if already paid") as a repayment of its own bill. Six of those,
///     ₹1,43,476.98, are the "payments" that cleared bills nobody had paid.
///
/// Every body here is verbatim from the owner's backup
/// (`smsgrid-data/payload.json`, 3,265 messages). Real SQLite on a temp file, never
/// `inMemoryDatabasePath`: two stores are compared, and that is the trap that lets
/// such a test pass with its fix reverted.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';

late RulesEngine engine;

int _seq = 0;

Future<Store> freshStore() async {
  final String path =
      '${Directory.systemTemp.path}/cardrow_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final Store store = await Store.open(path: path);
  addTearDown(() async {
    await store.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  });
  return store;
}

Future<void> add(
  Store store,
  String sender,
  String body,
  int at, {
  String? id,
}) async {
  await store.ingest(
    externalId: id ?? 'c_${body.hashCode}_$at',
    sender: sender,
    body: body,
    receivedAt: at,
    engine: engine,
  );
}

/// One card row's current cycle, as the Cards screen reads it.
Future<Map<String, Object?>> cycleOf(Store store, String issuer, String tail) async {
  final List<Map<String, Object?>> rows = await store.cardCycles();
  return rows.firstWhere(
    (Map<String, Object?> r) =>
        r['issuer'] == issuer && '${r['last4'] ?? ''}' == tail,
    orElse: () => <String, Object?>{},
  );
}

Future<int> cardCount(Store store) async =>
    ((await store.db.rawQuery('SELECT COUNT(*) AS n FROM cards')).first['n']! as num)
        .toInt();

const int kOct28 = 1793116200000;
const int kOct29 = 1793202600000;
const int kOct30 = 1793289000000;
const int kNov01 = 1793461800000;
const int kNov05 = 1793807400000;
const int kNov10 = 1794239400000;
const int kNov20 = 1795103400000;
const int kNov30 = 1795967400000;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('a bill reminder is not a repayment', () {
    test('the owner\'s 5005 reminder parses as nothing at all', () {
      const String body = '30-Nov-2026 is the last day to pay ICICI Credit card '
          'bill of Rs. 95818.62. To pay your bill instantly, use the Kotak Bank '
          'App. Kindly ignore if already paid.';
      expect(paymentOf(body, nowMs: kNov30), isNull,
          reason: 'asking for money is not paying it');
    });

    test('all six reminder shapes in the backup are refused', () {
      const List<String> bodies = <String>[
        '30-Nov-2026 is the last day to pay ICICI Credit card bill of Rs. 95818.62. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
        '30-Oct-2026 is the last day to pay ICICI Credit card bill of Rs. 3885.05. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
        '20-Nov-2026 is the last day to pay SLICE Credit Card bill of Rs. 21699.69. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
        '15-Nov-2026 is the last day to pay SLICE Credit Card bill of Rs. 4559.25. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
        '15-Dec-2026 is the last day to pay SLICE Credit Card bill of Rs. 9503.89. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
        '16-Dec-2026 is the last day to pay IDFC FIRST Bank Credit Card bill of Rs. 8010.48. '
            'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
      ];
      for (final String body in bodies) {
        expect(paymentOf(body, nowMs: kNov30), isNull, reason: body);
      }
    });

    test('a genuine repayment beside them still parses', () {
      final PaymentNotice? p = paymentOf(
        'Payment of Rs 37,000.00 has been received on your ICICI Bank Credit Card '
        'XX5005 through Bharat Bill Payment System on 03-NOV-26.',
        nowMs: kNov05,
      );
      expect(p, isNotNull);
      expect(p!.amount, 37000.0);
      expect(p.card.last4, '5005');
    });
  });

  group('a numberless alert does not mint a second card', () {
    // Not a fix, a measurement: two numberless alerts already resolved to one row
    // before this change, because the lookup at the top of `ensureCard` compares
    // NULL and '' as equal. Kept as a regression pin, not as proof of a repair.
    test('two numberless alerts resolve to one card', () async {
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      expect(await cardCount(store), 2);

      // `ensureCard` directly, because ingest runs the repair and the repair hides
      // what this test is about: the row a *write* creates. Two numberless alerts
      // must resolve to one row, so the second call returns the first one's id.
      final int first = await store.ensureCard(
          const CardId(issuer: 'icici'),
          executor: store.db);
      final int second = await store.ensureCard(
          const CardId(issuer: 'icici'),
          executor: store.db);
      expect(second, first,
          reason: 'a numberless alert must reuse the numberless row, not mint one');
      final int numberless = ((await store.db.rawQuery(
        "SELECT COUNT(*) AS n FROM cards WHERE issuer = 'icici' "
        "AND COALESCE(last4, '') = ''",
      )).first['n']! as num)
          .toInt();
      expect(numberless, 1);
      expect(await cardCount(store), 3);
    });

    test('the numberless row is the one reused, in order of arrival', () async {
      final Store store = await freshStore();
      // Numberless first, then the two named cards.
      await add(store, 'JX-KOTAKB-S',
          'Bill of INR 51527.95 for ICICI Credit card has been generated. Pay 3 '
          'days before 30-Sep-2026 to avoid late charges.', kOct28);
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 51,527.95 by 30-09-2026.', kOct29);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 2,023.60 by 20-10-2026.', kOct30);
      await add(store, 'JX-KOTAKB-S',
          'Bill of INR 3885.05 for ICICI Credit card has been generated. Pay 3 '
          'days before 30-Oct-2026 to avoid late charges.', kNov01);
      expect(await cardCount(store), 3);
      final int numberless = ((await store.db.rawQuery(
        "SELECT COUNT(*) AS n FROM cards WHERE issuer = 'icici' AND COALESCE(last4,'') = ''",
      )).first['n']! as num).toInt();
      expect(numberless, 1);
    });
  });

  group('a bill belongs to the card that names it', () {
    test('2000 keeps its own ₹32,975.40 when a numberless echo arrives', () async {
      final Store store = await freshStore();
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      // The echo: same figure, no tail.
      await add(store, 'JX-KOTAKB-S',
          'Bill of INR 32975.40 for ICICI Credit card has been generated. Pay 3 '
          'days before 20-Nov-2026 to avoid late charges.', kNov05);

      final Map<String, Object?> row2000 = await cycleOf(store, 'icici', '2000');
      expect(row2000['due_amount'] as num?, 32975.40);
      final Map<String, Object?> row5005 = await cycleOf(store, 'icici', '5005');
      expect(row5005['due_amount'] as num?, 95818.62);
    });

    test('a numberless restatement cannot overwrite a named bill', () async {
      // Straight at `upsertCardBill`, without ingest, because ingest's repair drains
      // the evidence this rule works on: it moves a numberless row's bill onto the
      // card its message names. What this test pins is the *write*: a numberless
      // restatement of a cycle whose row already holds a named card's bill must not
      // replace the figure. On the owner's ledger it did — 2000's ₹32,975.40 row was
      // overwritten by 5005's ₹95,818.62 echo, so 2000 lost its bill and 5005's
      // payment had nothing to clear.
      final Store store = await freshStore();
      await store.upsertCardBill(
        BillNotice(
          card: const CardId(issuer: 'icici', last4: '2000'),
          dueAmount: 32975.40,
          cycleKey: '2026-11',
          dueAt: null,
          minimumDue: null,
        ),
      );
      await store.upsertCardBill(
        BillNotice(
          card: const CardId(issuer: 'icici', last4: '5005'),
          dueAmount: 95818.62,
          cycleKey: '2026-11',
          dueAt: null,
          minimumDue: null,
        ),
      );
      // The echo: the owner's real numberless restatement of 5005's bill. Once a
      // named card bills that figure in that cycle, the echo is the same bill, and
      // filing it again on a card we cannot name is what created the phantom's row.
      final bool wrote = await store.upsertCardBill(
        BillNotice(
          card: const CardId(issuer: 'icici'),
          dueAmount: 95818.62,
          cycleKey: '2026-11',
          dueAt: null,
          minimumDue: null,
        ),
      );
      expect(wrote, isFalse, reason: 'the echo is a restatement, not new debt');

      final int numberless = await store.ensureCard(
          const CardId(issuer: 'icici'),
          executor: store.db);
      final List<Map<String, Object?>> phantomBills = await store.db.query(
        'card_bills',
        where: 'card_id = ? AND cycle_key = ?',
        whereArgs: <Object?>[numberless, '2026-11'],
      );
      expect(phantomBills, isEmpty,
          reason: 'no bill is filed on a card we cannot name beside the one that '
              'already states it');
      final Map<String, Object?> row2000 = await cycleOf(store, 'icici', '2000');
      expect(row2000['due_amount'] as num?, 32975.40,
          reason: '2000 keeps the bill its own message named');
      final Map<String, Object?> row5005 = await cycleOf(store, 'icici', '5005');
      expect(row5005['due_amount'] as num?, 95818.62);
    });

    test('a numberless bill with no twin is stored but never drawn as a card', () async {
      // Two separate rules, and the earlier version of this test conflated them.
      //
      // The bill is *kept*: V7's rule (pinned in card_merge_test.dart) is that an
      // unattributable row is left where it is, because it may be genuine debt from
      // a card whose tail the message omitted. What changed is the second rule — a
      // row with no number is not a card the owner holds, so `cardCycles` does not
      // draw it. On a screenshot `icici|null` read as a fourth ICICI card.
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      await add(store, 'JX-KOTAKB-S',
          'Bill of INR 51000.00 for ICICI Credit card has been generated. Pay 3 '
          'days before 30-Nov-2026 to avoid late charges.', kNov05);

      // Stored: the debt is not thrown away.
      final List<Map<String, Object?>> bills =
          await store.db.query('card_bills', where: "due_amount > 50000");
      expect(bills, isNotEmpty, reason: 'an unattributable bill is not deleted');

      // Not drawn: there is no tile for a card with no number.
      final List<Map<String, Object?>> drawn = await store.cardCycles();
      expect(drawn.every((Map<String, Object?> r) => '${r['last4'] ?? ''}'.isNotEmpty),
          isTrue,
          reason: 'every drawn row names a card the owner holds');
      expect(drawn.map((Map<String, Object?> r) => r['last4']).toList(),
          unorderedEquals(<String>['5005', '2000']));
    });
  });

  group('a card row never reports a negative outstanding', () {
    test('the screen says unattributed instead of "the bank owes me"', () async {
      // Built by hand on purpose: this is the state the shipped 1.8.0 produced, and
      // the guard must hold even if a future ingest path writes it again.
      final Map<String, Object?> row = <String, Object?>{
        'id': 8,
        'issuer': 'icici',
        'last4': null,
        'cycle_key': '2026-11',
        'due_amount': 32975.40,
        'paid': 97818.62,
        'outstanding': -64843.22,
        'unaccounted': 1,
      };
      expect(outstandingOf(row), 0.0, reason: 'a debt cannot be negative');
      expect(cardIsUnaccounted(row), isTrue);
      expect(cardHeadline(row, kNov30), kUnattributed);
      expect(cardHeadline(row, kNov30), isNot(contains('−')));
    });

    test('the detail page explains instead of printing a figure', () async {
      // The clamped ₹0 is not the debt either. A page that shows "₹0" over
      // ₹97,818.62 of repayments is the same lie in the other direction, so both
      // real numbers are named and no figure is subtracted.
      final String text = unaccountedExplanation(32975.40, 97818.62);
      expect(text, contains('97,818.62'));
      expect(text, contains('32,975.40'));
      expect(text, isNot(contains('64,843')));
      expect(text, isNot(contains('−')));
    });

    test('the shipped query flags such a row', () async {
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      // A repayment nobody can attribute, larger than the bill on the numberless
      // row. It lands on `icici|null`, whose bill is refused, so the row must read
      // unattributed rather than a debt.
      await add(store, 'JX-KOTAKB-S',
          'Hi SRI, ICICI Credit card bill payment of Rs. 97,818.62 was successful! '
          'T&C -Kotak811', kNov20);

      final List<Map<String, Object?>> rows = await store.cardCycles();
      final List<Map<String, Object?>> negatives = rows
          .where((Map<String, Object?> r) =>
              ((r['outstanding'] as num?) ?? 0).toDouble() < -0.005)
          .toList();
      expect(negatives, isEmpty, reason: 'no row may report a negative debt');
    });
  });

  group('the repair is idempotent', () {
    test('running it twice moves nothing', () async {
      final Store store = await freshStore();
      await add(store, 'JM-ICICIT-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
          'Rs. 95,818.62 by 30-11-2026.', kNov01);
      await add(store, 'JD-KOTAKD-S',
          'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
          'Rs. 32,975.40 by 20-11-2026.', kNov01);
      await add(store, 'JX-KOTAKB-S',
          'Bill of INR 51527.95 for ICICI Credit card has been generated.', kNov05);

      Future<String> fingerprint() async {
        final List<Map<String, Object?>> cards =
            await store.db.query('cards', orderBy: 'id');
        final List<Map<String, Object?>> bills =
            await store.db.query('card_bills', orderBy: 'id');
        final List<Map<String, Object?>> pays =
            await store.db.query('card_payments', orderBy: 'id');
        return '$cards|$bills|$pays';
      }

      // Run it once first, so the fingerprint is of a state the repair has already
      // settled: an empty numberless row is residue it is right to delete, and the
      // point of this test is that a *second* run moves nothing.
      await store.repairNumberlessCards();
      final String once = await fingerprint();
      await store.repairNumberlessCards();
      expect(await fingerprint(), once, reason: 'a second run must find nothing to do');
    });
  });
}
