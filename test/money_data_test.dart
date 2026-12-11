/// Money data: several accounts, a sender's whole conversation, and the cycle a
/// repayment belongs to.
///
/// These are the three questions the owner asked for by looking at the screen:
/// "why is only one balance shown", "show me the older messages from this sender",
/// and "why does the card still show last month's bill". Each one is a query
/// shape, so each one is tested against a real SQLite database.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/day_bucket.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const int kDay = 86400000;
int _seq = 0;

late RulesEngine engine;

/// Ingest one real SMS through the real classifier and extractor, so the money
/// columns (including `cash_flow`) are written by the code the app runs.
Future<bool> ingestSms(
  Store store,
  String body, {
  required int at,
  String sender = 'VM-ICICI',
}) {
  return store.ingest(
    externalId: 'sms_${_seq++}',
    sender: sender,
    body: body,
    receivedAt: at,
    engine: engine,
  );
}

/// The four SMS bodies the money scenarios are built from. They are the shapes
/// an Indian bank actually sends, so the numbers below are a contract about the
/// parser as much as about the totals.
const String kCardSpend = 'Rs 6,000.00 spent on ICICI Bank Credit Card XX5005 '
    'on 01-Dec-26. Avl Limit: Rs 94,000.00.';
const String kBankPaysCard = 'Rs 6,000.00 debited from A/c XX3202 towards ICICI '
    'Credit Card XX5005 payment on 05-Dec-26. Avl Bal: Rs 88,000.00.';
const String kAtm = 'Rs 2,000.00 withdrawn from ATM using your ICICI Bank Debit '
    'Card XX7777 on 06-Dec-26. Avl Bal: Rs 86,000.00.';
const String kSalary = 'INR 50,000.00 credited to your A/c XX3202 on 01-Dec-26. '
    'Salary for Nov 2026.';
const String kCardSpend100 = 'Rs 100.00 spent on ICICI Bank Credit Card XX5005 '
    'on 02-Dec-26. Avl Limit: Rs 99,900.00.';
const String kBankSpend = 'Rs 9,250.00 debited from A/c XX3202 at CROMA on '
    '03-Dec-26. Avl Bal: Rs 76,750.00.';
const String kBankPaysHdfc = 'Rs 10,000.00 debited from A/c XX3202 towards HDFC '
    'Bank Credit Card XX3344 bill payment on 04-Dec-26.';
const String kCashback = 'Rs 1,200.00 credited to A/c XX3202 as cashback on '
    '05-Dec-26.';
const String kCardConfirms = 'Payment of Rs 6,000.00 received on your ICICI '
    'Credit Card XX5005. Thank you.';

Future<Store> freshStore() async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  addTearDown(store.close);
  return store;
}

Future<int> addMessage(Store store, {required String sender, required String body, required int at}) async {
  final int id = _seq++;
  // threads.address is UNIQUE: a second message from the same sender joins the
  // existing conversation rather than minting a new one.
  final List<Map<String, Object?>> existing = await store.db.query(
    'threads',
    columns: <String>['id'],
    where: 'address = ?',
    whereArgs: <Object?>[sender],
    limit: 1,
  );
  final int threadId = existing.isNotEmpty
      ? (existing.first['id']! as num).toInt()
      : await store.db.insert('threads', <String, Object?>{
          'address': sender,
          'last_at': at,
          'category': 'transaction',
          'created_at': at,
        });
  return store.db.insert('messages', <String, Object?>{
    'external_id': 'm_$id',
    'thread_id': threadId,
    'sender': sender,
    'body': body,
    'received_at': at,
    'category': 'transaction',
    'confidence': 1.0,
    'created_at': at,
  });
}

Future<void> addTxn(
  Store store, {
  required int messageId,
  required double amount,
  required int at,
  String direction = 'debit',
  String? account,
  String? merchant,
  String? category,
  double? balance,
  String? instrument,
  String kind = 'spend',
}) async {
  await store.db.insert('transactions', <String, Object?>{
    'message_id': messageId,
    'direction': direction,
    'amount': amount,
    'account': account,
    'merchant': merchant,
    'category': category,
    'balance': balance,
    'occurred_at': at,
    'kind': kind,
    'instrument': instrument,
  });
}

void main() {
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  setUp(() => _seq = 0);

  group('accounts', () {
    test('every account keeps its own newest balance', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      final int m1 = await addMessage(store, sender: 'ICICI', body: 'a', at: base);
      final int m2 = await addMessage(store, sender: 'HDFC', body: 'b', at: base + kDay);
      final int m3 = await addMessage(store, sender: 'ICICI', body: 'c', at: base + 2 * kDay);

      await addTxn(store,
          messageId: m1, amount: 100, at: base,
          account: 'ICICI A/c XX3202', balance: 52000, instrument: 'account');
      await addTxn(store,
          messageId: m2, amount: 200, at: base + kDay,
          account: 'HDFC A/c XX1111', balance: 81000, instrument: 'account');
      // The later ICICI message wins for that account.
      await addTxn(store,
          messageId: m3, amount: 300, at: base + 2 * kDay,
          account: 'ICICI A/c XX3202', balance: 50500, instrument: 'account');

      final List<Map<String, Object?>> balances = await store.latestBalances();
      expect(balances, hasLength(2), reason: 'one row per account, not one row total');
      final Map<String, double> byAccount = <String, double>{
        for (final Map<String, Object?> row in balances)
          '${row['account']}': (row['balance']! as num).toDouble(),
      };
      expect(byAccount['ICICI A/c XX3202'], 50500,
          reason: 'the newest message for an account, not the first');
      expect(byAccount['HDFC A/c XX1111'], 81000);
    });

    test('a credit-card limit is not an account balance', () async {
      final Store store = await freshStore();
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      final int m = await addMessage(store, sender: 'ICICI', body: 'x', at: at);
      await addTxn(store,
          messageId: m, amount: 10, at: at,
          account: 'ICICI Card XX5005', balance: 99900,
          instrument: 'credit_card');
      expect(await store.latestBalances(), isEmpty,
          reason: 'cards have their own section and their own numbers');
    });
  });

  group('a conversation', () {
    test('one sender, oldest first, nobody else', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      final int a1 = await addMessage(store, sender: 'VM-ICICI', body: 'first', at: base);
      final int b1 = await addMessage(store, sender: 'VM-HDFC', body: 'other', at: base + 1);
      final int a2 = await addMessage(store, sender: 'VM-ICICI', body: 'second', at: base + 2);
      final int a3 = await addMessage(store, sender: 'VM-ICICI', body: 'third', at: base + 3);
      expect(<int>[a1, b1, a2, a3], hasLength(4));

      final List<Map<String, Object?>> thread =
          await store.messagesFromSender('VM-ICICI');
      expect(thread, hasLength(3), reason: 'only this sender');
      expect(thread.map((Map<String, Object?> r) => r['body']).toList(),
          <String>['first', 'second', 'third'], reason: 'a chat reads oldest first');
    });
  });

  group('drill-downs', () {
    test('a category opens exactly its own payments', () async {
      final Store store = await freshStore();
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      final int m = await addMessage(store, sender: 'VPA', body: 'x', at: at);
      await addTxn(store, messageId: m, amount: 100, at: at, category: 'food', merchant: 'Swiggy');
      await addTxn(store, messageId: m, amount: 200, at: at, category: 'travel', merchant: 'Uber');
      await addTxn(store, messageId: m, amount: 300, at: at, category: 'food', merchant: 'Zomato');

      final List<Map<String, Object?>> food =
          await store.transactions(category: 'food');
      expect(food, hasLength(2));
      expect(food.every((Map<String, Object?> r) => r['category'] == 'food'), isTrue);
      // Every row can still open its source SMS from a drill-down.
      expect(food.every((Map<String, Object?> r) => r['message_id_ref'] != null), isTrue);
    });

    test('a merchant opens exactly its own payments', () async {
      final Store store = await freshStore();
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      final int m = await addMessage(store, sender: 'VPA', body: 'x', at: at);
      await addTxn(store, messageId: m, amount: 100, at: at, category: 'food', merchant: 'Swiggy');
      await addTxn(store, messageId: m, amount: 200, at: at, category: 'food', merchant: 'Zomato');
      final List<Map<String, Object?>> rows =
          await store.transactions(merchant: 'Swiggy');
      expect(rows, hasLength(1));
      expect(rows.single['amount'], 100);
    });
  });

  group('repayments land on the bill they pay', () {
    late int dueJan5;

    setUp(() {
      dueJan5 = DateTime.utc(2027, 1, 5).millisecondsSinceEpoch;
    });

    test('a December bill paid on 2 January clears December', () async {
      final Store store = await freshStore();
      const CardId card = CardId(issuer: 'icici', last4: '5005');
      await store.upsertCardBill(
        BillNotice(
          card: card,
          dueAmount: 60000,
          dueAt: dueJan5,
          cycleKey: '2027-01',
        ),
      );

      // Paid two days after the due date, in the same month.
      await store.recordCardPayment(
        const PaymentNotice(card: card, amount: 60000, source: 'card'),
        paidAt: dueJan5 + 2 * kDay,
      );

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, hasLength(1));
      expect((cycles.single['outstanding']! as num).toDouble(), 0,
          reason: 'the bill is settled, not still owed');
      expect((cycles.single['paid']! as num).toDouble(), 60000);
    });

    test('paying across a month boundary still finds the bill', () async {
      final Store store = await freshStore();
      const CardId card = CardId(issuer: 'icici', last4: '5005');
      // A bill whose due date is 5 January, paid on 28 December.
      await store.upsertCardBill(
        BillNotice(
          card: card,
          dueAmount: 20000,
          dueAt: dueJan5,
          cycleKey: '2027-01',
        ),
      );
      final int dec28 = DateTime.utc(2026, 12, 28).millisecondsSinceEpoch;
      await store.recordCardPayment(
        const PaymentNotice(card: card, amount: 20000, source: 'bank'),
        paidAt: dec28,
      );

      final List<Map<String, Object?>> rows =
          await store.db.query('card_payments');
      expect(rows.single['cycle_key'], '2027-01',
          reason: 'the cycle follows the bill, not the payment month');
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect((cycles.single['outstanding']! as num).toDouble(), 0);
    });

    test('a settled bill past its grace window is awaiting the next cycle', () {
      final int now = dueJan5 + 11 * kDay;
      expect(
        billAwaitsNextCycle(
          cycleKey: '2027-01',
          dueAt: dueJan5,
          outstanding: 0,
          nowMs: now,
        ),
        isTrue,
      );
      expect(
        billAwaitsNextCycle(
          cycleKey: '2027-01',
          dueAt: dueJan5,
          outstanding: 0,
          nowMs: dueJan5 + 3 * kDay,
        ),
        isFalse,
        reason: 'inside the grace window it is still the current statement',
      );
      expect(
        billAwaitsNextCycle(
          cycleKey: '2027-01',
          dueAt: dueJan5,
          outstanding: 1,
          nowMs: now,
        ),
        isFalse,
        reason: 'an unpaid bill is never "awaiting the next statement"',
      );
    });
  });

  // -------------------------------------------------------------------------
  // cash_flow: what actually moved through a bank account
  // -------------------------------------------------------------------------

  group('cash_flow', () {
    test('a card purchase, the bank debit that pays it, an ATM withdrawal and a '
        'salary net out to +42,000', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      // The card's own ₹6,000 is a card-side echo: the money crossed the bank
      // once, in the debit that paid the bill. Counting both would show -12,000.
      await ingestSms(store, kCardSpend, at: base);
      await ingestSms(store, kBankPaysCard, at: base + 4 * kDay);
      await ingestSms(store, kAtm, at: base + 5 * kDay);
      await ingestSms(store, kSalary, at: base + 6 * kDay);

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), 42000.0,
          reason: '-6,000 card payment -2,000 ATM +50,000 salary');
      expect((s['withdrawals']! as num).toDouble(), 2000.0);
      expect((s['count']! as num).toInt(), 4);
    });

    test('a card purchase plus the bank debit that pays it is -6,000, not '
        '-12,000', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await ingestSms(store, kCardSpend100, at: base);
      await ingestSms(store, kBankPaysCard, at: base + kDay);

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), -6000.0);
      // The card-side ₹100 is still spending for the breakdown; it just is not a
      // second movement of cash.
      expect((s['debit']! as num).toDouble(), 100.0);
    });

    test('ATM, a bank spend, a card bill and income net out to -20,050', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await ingestSms(store, kAtm, at: base);
      await ingestSms(store, kBankSpend, at: base + kDay);
      await ingestSms(store, kBankPaysHdfc, at: base + 2 * kDay);
      await ingestSms(store, kCashback, at: base + 3 * kDay);

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), -20050.0,
          reason: '-2,000 -9,250 -10,000 +1,200');
    });

    test('one card payment seen twice is -6,000, not -12,000', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      // The bank reports the debit; the issuer confirms it. Both are stored
      // identically by kind and instrument, which is why the column exists.
      await ingestSms(store, kBankPaysCard, at: base);
      await ingestSms(store, kCardConfirms, at: base);

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), -6000.0);
      // The breakdown must agree with the hero. This used to assert 12,000 with the
      // reasoning "both rows are card payments to the breakdown" — but the tile is
      // drawn directly under a hero saying 6,000, so the two numbers contradicted
      // each other on screen. Only the row that moves cash counts.
      expect((s['card_payments']! as num).toDouble(), 6000.0,
          reason: 'the tile under the hero must agree with the hero');

      final List<Map<String, Object?>> rows = await store.db.query(
        'transactions',
        columns: <String>['cash_flow', 'message_id'],
        orderBy: 'id ASC',
      );
      expect(rows.map((Map<String, Object?> r) => r['cash_flow']), <int>[1, 0],
          reason: 'the bank debit moves cash; the card confirmation does not');
    });

    test('a card-side row is never counted, whatever its kind or instrument',
        () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await ingestSms(store, kCardSpend, at: base);
      await ingestSms(store, kCardConfirms, at: base + kDay);

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), 0.0,
          reason: 'no money crossed a bank account in either message');
    });
  });

  // -------------------------------------------------------------------------
  // the v8 -> v9 backfill
  // -------------------------------------------------------------------------

  group('schema 9', () {
    test('an existing v8 ledger is backfilled from its own SMS text', () async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_v9');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/legacy.db';
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;

      // A genuine v8 database: the v6 shape plus what v7 and v8 changed, with no
      // cash_flow column and rows written the way the old ingest wrote them.
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 8,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
          },
        ),
      );
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'VM-ICICI',
        'last_at': base,
        'category': 'transaction',
        'created_at': base,
      });
      final int bankMsg = await legacy.insert('messages', <String, Object?>{
        'external_id': 'sms_bank',
        'thread_id': threadId,
        'sender': 'VM-ICICI',
        'body': kBankPaysCard,
        'received_at': base,
        'category': 'transaction',
        'confidence': 1.0,
        'created_at': base,
      });
      final int cardMsg = await legacy.insert('messages', <String, Object?>{
        'external_id': 'sms_card',
        'thread_id': threadId,
        'sender': 'VM-ICICI',
        'body': kCardConfirms,
        'received_at': base + kDay,
        'category': 'transaction',
        'confidence': 1.0,
        'created_at': base + kDay,
      });
      for (final int messageId in <int>[bankMsg, cardMsg]) {
        await legacy.insert('transactions', <String, Object?>{
          'message_id': messageId,
          'direction': 'debit',
          'kind': 'card_payment',
          'instrument': 'credit_card',
          'amount': 6000.0,
          'currency': 'INR',
          'occurred_at': base,
          // Deliberately the same text on both rows: the old build had nothing
          // else, and the point of the backfill is that it reads the *message*.
          'raw': 'rs 6000 debited',
        });
      }
      await legacy.close();

      final Store store = await Store.open(path: path);
      addTearDown(store.close);

      final List<Map<String, Object?>> rows = await store.db.query(
        'transactions',
        columns: <String>['id', 'cash_flow'],
        orderBy: 'id ASC',
      );
      expect(rows, hasLength(2), reason: 'the migration must not drop rows');
      expect(rows.map((Map<String, Object?> r) => r['cash_flow']), <int>[1, 0],
          reason: 'the A/c debit moves money; the card confirmation does not');

      final Map<String, Object?> s = await store.ledgerSummary();
      expect((s['cash_net']! as num).toDouble(), -6000.0,
          reason: 'the old ledger now reports the number it always meant');
    });

    test('a fresh install has the column too', () async {
      final Store store = await freshStore();
      final List<Map<String, Object?>> columns =
          await store.db.rawQuery('PRAGMA table_info(transactions)');
      expect(
        columns.any((Map<String, Object?> c) => c['name'] == 'cash_flow'),
        isTrue,
      );
    });
  });

  // -------------------------------------------------------------------------
  // one local day
  // -------------------------------------------------------------------------

  group('local days', () {
    test('a spend at 02:00 IST lands in that local day, not the UTC one', () async {
      final Store store = await freshStore();
      // 05 Dec 2026, 20:30 UTC is 06 Dec 02:00 in India. Flooring to UTC would
      // put this bar on the 5th, while every screen labels it the 6th.
      final int at = DateTime.utc(2026, 12, 5, 20, 30).millisecondsSinceEpoch;
      await ingestSms(store, kBankSpend, at: at);

      final List<Map<String, Object?>> byDay =
          await store.spendByDay(sinceMs: at - kDay);
      expect(byDay, hasLength(1));
      final int bucket = (byDay.single['day']! as num).toInt();
      expect(bucket, localDayStartMs(at),
          reason: 'the bucket is the local midnight the screen keys on');

      // The bucket is the instant minus its own local time of day, checked against
      // the zone the test is actually running in rather than a hardcoded +05:30,
      // so this holds on a UTC CI box and on the owner's phone alike.
      final DateTime local = DateTime.fromMillisecondsSinceEpoch(at);
      final int timeOfDay = local.hour * 3600000 +
          local.minute * 60000 +
          local.second * 1000 +
          local.millisecond;
      expect(bucket, at - timeOfDay,
          reason: 'local midnight, by this machine\'s own zone');
      expect(DateTime.fromMillisecondsSinceEpoch(bucket).hour, 0);
      expect(DateTime.fromMillisecondsSinceEpoch(bucket).minute, 0);

      // And where the zone is not UTC, the answer must genuinely differ from the
      // floor the old SQL produced — otherwise this test proves nothing.
      final int utcFloor = at ~/ kDay * kDay;
      if (local.timeZoneOffset.inMinutes != 0) {
        expect(bucket, isNot(utcFloor),
            reason: 'the old UTC floor put an 02:00 IST spend on the wrong day');
      }
      expect((byDay.single['amount']! as num).toDouble(), 9250.0);
      expect((byDay.single['count']! as num).toInt(), 1);
    });

    test('two spends in one local day are one bucket; the next day is another',
        () async {
      final Store store = await freshStore();
      // Anchored to a local midnight, not to "now minus two days". The old anchor
      // was the wall clock, so an hour after 23:00 local the +1h spend crossed into
      // the next day and the test failed on the clock rather than on the code — it
      // only ever passed on a machine running it before 23:00 in its own zone.
      final int now = DateTime.now().millisecondsSinceEpoch;
      final DateTime today = DateTime.fromMillisecondsSinceEpoch(now);
      final int midnight = today.millisecondsSinceEpoch -
          (today.hour * 3600000 +
              today.minute * 60000 +
              today.second * 1000 +
              today.millisecond);
      final int day1 = midnight - 2 * kDay;
      await ingestSms(store, kBankSpend, at: day1);
      await ingestSms(store, kBankSpend, at: day1 + 3600000);
      await ingestSms(store, kBankSpend, at: day1 + 2 * kDay);

      final List<Map<String, Object?>> byDay =
          await store.spendByDay(sinceMs: day1 - kDay);
      expect(byDay, hasLength(2), reason: 'one bucket per local day');
      expect((byDay.first['count']! as num).toInt(), 2);
      expect((byDay.first['amount']! as num).toDouble(), 18500.0);
      expect((byDay.last['day']! as num).toInt() - (byDay.first['day']! as num).toInt(),
          greaterThanOrEqualTo(kDay - 3600000));
    });
  });

  // -------------------------------------------------------------------------
  // delete everything
  // -------------------------------------------------------------------------

  group('clearAll', () {
    test('erases the card ledger, not just the messages', () async {
      final Store store = await freshStore();
      final int base = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await ingestSms(
        store,
        'Your ICICI Bank Credit Card XX5005 total amount due is Rs.60,000 '
        'on 25 Dec 2026. Pay now to avoid late fee.',
        at: base,
      );
      await ingestSms(store, kBankPaysCard, at: base + kDay);

      expect(await store.db.query('cards'), isNotEmpty,
          reason: 'the fixture must actually create a card first');
      expect(await store.db.query('card_bills'), isNotEmpty);

      await store.clearAll(includeRules: true);

      for (final String table in <String>[
        'messages', 'threads', 'transactions', 'reminders', 'deliveries',
        'codes', 'cards', 'card_bills', 'card_payments', 'user_rules',
      ]) {
        expect(await store.db.query(table), isEmpty,
            reason: '$table must be empty after clearAll');
      }
    });
  });
}
