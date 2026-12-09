/// Money data: several accounts, a sender's whole conversation, and the cycle a
/// repayment belongs to.
///
/// These are the three questions the owner asked for by looking at the screen:
/// "why is only one balance shown", "show me the older messages from this sender",
/// and "why does the card still show last month's bill". Each one is a query
/// shape, so each one is tested against a real SQLite database.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/data/store.dart';

const int kDay = 86400000;
int _seq = 0;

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
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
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
}
