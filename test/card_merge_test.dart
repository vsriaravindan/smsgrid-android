/// Tests for the version 7 card repair.
///
/// The migration reasons about rows an older build minted, and the only thing
/// that can overrule a wrong stored tail is the SMS the row's bills and payments
/// point at. So these tests build a genuine v6 database with those messages in
/// it, close it, and reopen through [Store] — the same path a real phone takes.
/// Asserting against mocks here would only prove that the mocks agree with the
/// code under test.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/data/store.dart';

int _seq = 0;
const int _kDay = 86400000;

Future<String> _legacyPath() async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_cards');
  addTearDown(() => dir.delete(recursive: true));
  return '${dir.path}/legacy.db';
}

/// A real v6 database: v1 tables plus the card tables, stamped at version 6 so
/// that reopening through [Store] runs the v7 upgrade branch.
Future<Database> _openV6(String path) {
  return databaseFactory.openDatabase(
    path,
    options: OpenDatabaseOptions(
      version: 6,
      onCreate: (Database db, int version) => Store.createV6Schema(db),
    ),
  );
}

Future<int> _message(Database db, String body, {int at = 1000}) async {
  final int id = _seq++;
  final int threadId = await db.insert('threads', <String, Object?>{
    'address': 'VM-LEGACY-$id',
    'last_at': at,
    'category': 'transaction',
    'created_at': at,
  });
  return db.insert('messages', <String, Object?>{
    'external_id': 'legacy_$id',
    'thread_id': threadId,
    'sender': 'VM-LEGACY',
    'body': body,
    'received_at': at,
    'category': 'transaction',
    'confidence': 1.0,
    'created_at': at,
  });
}

Future<int> _card(
  Database db, {
  required String issuer,
  String? last4,
  String? label,
  int? cycleDay,
}) {
  return db.insert('cards', <String, Object?>{
    'issuer': issuer,
    'last4': last4,
    'label': label,
    'cycle_day': cycleDay,
    'created_at': 1000,
  });
}

Future<int> _bill(
  Database db, {
  required int cardId,
  String cycle = '2026-12',
  required double due,
  int? messageId,
  int updatedAt = 1000,
}) {
  return db.insert('card_bills', <String, Object?>{
    'card_id': cardId,
    'cycle_key': cycle,
    'due_amount': due,
    'statement_at': updatedAt,
    'message_id': messageId,
    'updated_at': updatedAt,
  });
}

Future<int> _payment(
  Database db, {
  required int cardId,
  required double amount,
  required int paidAt,
  required String dedupeKey,
  int? messageId,
  String source = 'card',
}) {
  return db.insert('card_payments', <String, Object?>{
    'card_id': cardId,
    'cycle_key': '2026-11',
    'amount': amount,
    'paid_at': paidAt,
    'source': source,
    'dedupe_key': dedupeKey,
    'message_id': messageId,
  });
}

Future<Store> _migrated(String path) async {
  final Store store = await Store.open(path: path);
  addTearDown(store.close);
  return store;
}

/// Stable, order-independent text of a table, for comparing before and after.
List<String> _snapshot(List<Map<String, Object?>> rows) {
  final List<String> out = <String>[
    for (final Map<String, Object?> row in rows)
      (row.entries.map((MapEntry<String, Object?> e) => '${e.key}=${e.value}').toList()
        ..sort())
          .join(','),
  ]..sort();
  return out;
}

Future<List<Map<String, Object?>>> _rowsFor(
  Store store,
  String table,
  int cardId,
) {
  return store.db.query(table, where: 'card_id = ?', whereArgs: <Object?>[cardId]);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() => _seq = 0);

  group('v7 card fold', () {
    test('a phantom tailed row folds into the card its messages name', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(
        legacy,
        issuer: 'icici',
        last4: '5005',
        label: 'Amazon Pay',
      );
      final int phantom = await _card(legacy, issuer: 'icici', last4: '3202');
      final int billId = await _bill(
        legacy,
        cardId: phantom,
        due: 60000,
        messageId: messageId,
      );
      await legacy.close();

      final Store store = await _migrated(path);
      expect(await store.db.getVersion(), kSchemaVersion);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1), reason: 'the phantom row is gone');
      expect(cards.single['id'], real);
      expect(cards.single['last4'], '5005');
      expect(cards.single['label'], 'Amazon Pay');

      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(1));
      expect((bills.single['card_id']! as num).toInt(), real);
      expect(bills.single['id'], billId, reason: 're-pointed, not recreated');
      expect(
        (bills.single['message_id']! as num).toInt(),
        messageId,
        reason: 'the evidence link survives, so the next migration can still see it',
      );
      expect(phantom, isNot(real));
    });

    test('a numberless row whose messages name a tail folds into that card',
        () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      final int numberless = await _card(legacy, issuer: 'icici');
      await _bill(
        legacy,
        cardId: numberless,
        due: 60000,
        messageId: messageId,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1));
      expect(cards.single['id'], real);
      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(1));
      expect((bills.single['card_id']! as num).toInt(), real);
    });

    test('a numberless row becomes the card its messages name when no row exists',
        () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int numberless = await _card(legacy, issuer: 'icici');
      await _bill(
        legacy,
        cardId: numberless,
        due: 60000,
        messageId: messageId,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1), reason: 'the numberless row was folded, not left beside a new one');
      expect(cards.single['last4'], '5005');
      final int cardId = (cards.single['id']! as num).toInt();
      expect(await _rowsFor(store, 'card_bills', cardId), hasLength(1));
    });

    test('a numberless alert is left alone when two cards share the issuer',
        () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int msg5005 = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int msg2000 = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX2000 total due Rs 32975',
      );
      final int card5005 = await _card(legacy, issuer: 'icici', last4: '5005');
      final int card2000 = await _card(legacy, issuer: 'icici', last4: '2000');
      final int numberless = await _card(legacy, issuer: 'icici');
      final int bill5005 =
          await _bill(legacy, cardId: card5005, due: 60000, messageId: msg5005);
      final int bill2000 =
          await _bill(legacy, cardId: card2000, due: 32975, messageId: msg2000);
      // No message link: nothing names the card, and two genuine ICICI cards
      // make it unattributable.
      final int billNumberless =
          await _bill(legacy, cardId: numberless, due: 9000);
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(3), reason: 'both genuine cards and the alert survive');
      final Set<String?> tails =
          cards.map((Map<String, Object?> c) => c['last4'] as String?).toSet();
      expect(tails, <String?>{
        '5005',
        '2000',
        null,
      }, reason: 'nothing was merged away, including the numberless row');

      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(3));
      expect(
        bills.where((Map<String, Object?> b) => (b['card_id']! as num).toInt() == numberless),
        hasLength(1),
        reason: 'the unattributable bill did not move',
      );
      expect(
        bills.firstWhere((Map<String, Object?> b) => b['cycle_key'] == '2026-12' &&
            (b['card_id']! as num).toInt() == card5005)['id'],
        bill5005,
      );
      expect(
        bills.firstWhere((Map<String, Object?> b) => (b['card_id']! as num).toInt() == card2000)['id'],
        bill2000,
      );
      expect(
        bills.firstWhere((Map<String, Object?> b) => (b['card_id']! as num).toInt() == numberless)['id'],
        billNumberless,
      );
    });

    test('two genuine cards keep their own bills and payments', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int at = DateTime.utc(2026, 11, 10, 12).millisecondsSinceEpoch;

      final int billMsg5005 = await _message(
        legacy,
        'ICICI Bank Credit Card XX5005 statement for Nov 2026. Total amount due '
        'Rs.60,000 due date 25-11-2026.',
      );
      final int payMsg5005 = await _message(
        legacy,
        'ICICI Bank Credit Card XX5005: Payment of Rs.6,000.00 received. Thank you.',
      );
      final int billMsg2000 = await _message(
        legacy,
        'ICICI Bank Credit Card XX2000 statement for Nov 2026. Total amount due '
        'Rs.32,975.40 due date 20-11-2026.',
      );
      final int payMsg2000 = await _message(
        legacy,
        'ICICI Bank Credit Card XX2000: Payment of Rs.4,000.00 received. Thank you.',
      );

      final int card5005 = await _card(
        legacy,
        issuer: 'icici',
        last4: '5005',
        label: 'Amazon Pay',
      );
      final int card2000 = await _card(
        legacy,
        issuer: 'icici',
        last4: '2000',
        label: 'Coral',
      );
      await _bill(legacy, cardId: card5005, due: 60000, messageId: billMsg5005);
      await _bill(legacy, cardId: card2000, due: 32975.4, messageId: billMsg2000);

      final String key5005 =
          paymentKey(CardId(issuer: 'icici', last4: '5005'), 6000, at);
      final String key2000 =
          paymentKey(CardId(issuer: 'icici', last4: '2000'), 4000, at);
      final int pay5005 = await _payment(
        legacy,
        cardId: card5005,
        amount: 6000,
        paidAt: at,
        dedupeKey: key5005,
        messageId: payMsg5005,
      );
      final int pay2000 = await _payment(
        legacy,
        cardId: card2000,
        amount: 4000,
        paidAt: at,
        dedupeKey: key2000,
        messageId: payMsg2000,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards =
          await store.db.query('cards', orderBy: 'id ASC');
      expect(cards, hasLength(2), reason: 'issuer alone must never decide a merge');
      expect(cards.map((Map<String, Object?> c) => c['last4']).toList(), <String?>['5005', '2000']);

      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(2));
      expect(await _rowsFor(store, 'card_bills', card5005), hasLength(1));
      expect(await _rowsFor(store, 'card_bills', card2000), hasLength(1));

      final List<Map<String, Object?>> payments = await store.db.query('card_payments');
      expect(payments, hasLength(2));
      final Map<String, Object?> p5005 = payments.firstWhere(
          (Map<String, Object?> p) => (p['id']! as num).toInt() == pay5005);
      final Map<String, Object?> p2000 = payments.firstWhere(
          (Map<String, Object?> p) => (p['id']! as num).toInt() == pay2000);
      expect((p5005['card_id']! as num).toInt(), card5005);
      expect((p2000['card_id']! as num).toInt(), card2000);
      expect(p5005['dedupe_key'], key5005,
          reason: 'a genuine card keeps the key the app itself computed');
      expect(p2000['dedupe_key'], key2000);

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, hasLength(2));
    });

    test('a payment moved off a phantom row is re-keyed and the duplicate collapses',
        () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int day = DateTime.utc(2026, 11, 10, 12).millisecondsSinceEpoch;

      final int messageId = await _message(
        legacy,
        'ICICI Bank Credit Card XX5005: Payment of Rs.500.00 received. Thank you.',
      );
      final int otherMessageId = await _message(
        legacy,
        'ICICI Bank Credit Card XX5005: Payment of Rs.700.00 received. Thank you.',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      final int phantom = await _card(legacy, issuer: 'icici', last4: '3202');
      await _bill(legacy, cardId: real, due: 20000, messageId: messageId);

      final String realKey =
          paymentKey(CardId(issuer: 'icici', last4: '5005'), 500, day);
      await _payment(
        legacy,
        cardId: real,
        amount: 500,
        paidAt: day,
        dedupeKey: realKey,
        messageId: messageId,
      );
      // The same repayment, already recorded against the phantom card.
      await _payment(
        legacy,
        cardId: phantom,
        amount: 500,
        paidAt: day,
        dedupeKey: paymentKey(CardId(issuer: 'icici', last4: '3202'), 500, day),
        messageId: messageId,
      );
      // A different repayment on the phantom must move, not vanish.
      await _payment(
        legacy,
        cardId: phantom,
        amount: 700,
        paidAt: day + _kDay,
        dedupeKey: paymentKey(CardId(issuer: 'icici', last4: '3202'), 700, day + _kDay),
        messageId: otherMessageId,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1));
      expect(cards.single['id'], real);

      final List<Map<String, Object?>> payments = await _rowsFor(
        store,
        'card_payments',
        real,
      );
      expect(payments, hasLength(2), reason: 'the 500 duplicate is dropped, the 700 moves');
      final List<double> amounts = payments
          .map((Map<String, Object?> p) => (p['amount']! as num).toDouble())
          .toList()
        ..sort();
      expect(amounts, <double>[500, 700]);
      // The row that moved gets the current key shape. The ₹500 that was already on
      // the real card is untouched: a migration re-points rows, it does not rewrite
      // the keys of rows it did not touch, and the old key is harmless now that
      // uniqueness is per-message rather than per-movement.
      for (final Map<String, Object?> payment in payments) {
        final double amount = (payment['amount']! as num).toDouble();
        if (amount != 700) continue;
        final String key = payment['dedupe_key']! as String;
        final int paidAt = (payment['paid_at']! as num).toInt();
        final int? keyMessage = (payment['message_id'] as num?)?.toInt();
        expect(key, startsWith('card$real|'), reason: 're-keyed to the real card');
        expect(
          key,
          paymentKeyOf(real, amount, paidAt, keyMessage),
          reason: 'the moved row keys exactly as a freshly recorded one would',
        );
      }
      expect(await _rowsFor(store, 'card_payments', phantom), isEmpty);
    });

    test('an empty row does not make a numberless alert look ambiguous', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      await _bill(legacy, cardId: real, due: 60000, messageId: messageId);
      // Residue with a tail: it has no data, so it is not a second card.
      await _card(legacy, issuer: 'icici', last4: '2000');
      final int numberless = await _card(legacy, issuer: 'icici');
      final int numberlessBill = await _bill(
        legacy,
        cardId: numberless,
        cycle: '2026-11',
        due: 9000,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1), reason: 'the residue is gone and the alert joined the real card');
      expect(cards.single['id'], real);
      expect(
        await _rowsFor(store, 'card_bills', real),
        hasLength(2),
        reason: 'the numberless bill moved, its cycle had no row on the target',
      );
      final List<Map<String, Object?>> moved = await store.db.query(
        'card_bills',
        where: 'id = ?',
        whereArgs: <Object?>[numberlessBill],
      );
      expect(moved, hasLength(1), reason: 're-pointed rather than recreated');
      expect((moved.single['card_id']! as num).toInt(), real);

      // A second run must not now decide the alert was ambiguous after all.
      await Store.repairCardsV7(store.db);
      expect((await store.db.query('cards')).single['id'], real);
      expect(await _rowsFor(store, 'card_bills', real), hasLength(2));
    });

    test('a cycle collision keeps the newer bill, never two for one cycle', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      final int phantom = await _card(legacy, issuer: 'icici', last4: '3202');
      await _bill(
        legacy,
        cardId: real,
        cycle: '2026-12',
        due: 60000,
        messageId: messageId,
        updatedAt: 1000,
      );
      // The phantom row carries the correction to the same cycle.
      await _bill(
        legacy,
        cardId: phantom,
        cycle: '2026-12',
        due: 55000,
        messageId: messageId,
        updatedAt: 2000,
      );
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      expect(bills, hasLength(1), reason: 'one row per (card, cycle)');
      expect((bills.single['card_id']! as num).toInt(), real);
      expect((bills.single['due_amount']! as num).toDouble(), 55000,
          reason: "the newer announcement is the correction");
      expect((bills.single['updated_at']! as num).toInt(), 2000);
    });

    test('a card row with no bills and no payments is deleted', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      await _bill(legacy, cardId: real, due: 60000, messageId: messageId);
      await _card(legacy, issuer: 'icici', last4: '9999');
      await _card(legacy, issuer: 'hdfc');
      await legacy.close();

      final Store store = await _migrated(path);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards, hasLength(1), reason: 'only residue was removed');
      expect(cards.single['id'], real);
    });

    test('a second repair run changes nothing', () async {
      final String path = await _legacyPath();
      final Database legacy = await _openV6(path);
      final int messageId = await _message(
        legacy,
        'Your ICICI Bank Credit Card XX5005 total due Rs 60000',
      );
      final int real = await _card(legacy, issuer: 'icici', last4: '5005');
      final int phantom = await _card(legacy, issuer: 'icici', last4: '3202');
      await _bill(legacy, cardId: phantom, due: 60000, messageId: messageId);
      await _payment(
        legacy,
        cardId: phantom,
        amount: 500,
        paidAt: 5000,
        dedupeKey: 'icici|3202|500.00|1970-01-01',
        messageId: messageId,
      );
      await _card(legacy, issuer: 'icici', last4: '9999');
      await legacy.close();

      final Store store = await _migrated(path);
      expect(await store.db.getVersion(), kSchemaVersion);

      final List<String> cardsBefore =
          _snapshot(await store.db.query('cards', orderBy: 'id ASC'));
      final List<String> billsBefore = _snapshot(await store.db.query('card_bills'));
      final List<String> paymentsBefore =
          _snapshot(await store.db.query('card_payments'));

      await Store.repairCardsV7(store.db);

      expect(_snapshot(await store.db.query('cards', orderBy: 'id ASC')), cardsBefore);
      expect(_snapshot(await store.db.query('card_bills')), billsBefore);
      expect(_snapshot(await store.db.query('card_payments')), paymentsBefore);
      expect((await store.db.query('cards')).single['id'], real);
    });
  });
}
