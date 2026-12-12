/// The junk message must never reach the ledger, end to end.
///
/// `money.dart` refusing it is necessary and not sufficient: ingest is what writes
/// the `transactions` row, and the Money hero sums whatever is in that table. This
/// file drives the real store against a real SQLite file (never
/// `inMemoryDatabasePath`, which is one shared database per process) so the
/// absence of the row is proven where the hero reads it.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

/// A fresh database on its own file, so two opens cannot inherit each other's
/// rows. This is the trap from AGENTS.md, and the reason for the file path.
Future<Store> freshStore() async {
  final String path =
      '${Directory.systemTemp.path}/money_guard_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final Store store = await Store.open(path: path);
  addTearDown(() async {
    await store.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  });
  return store;
}

int _seq = 0;

const String kJunkBody =
    'sghkkbcrty \$300000, -₹1,997,000,000 spent from your account';
const String kJunkSender = '+917****6561';

Future<bool> add(
  Store store,
  String body, {
  required String sender,
  int? at,
  String? id,
}) {
  return store.ingest(
    externalId: id ?? 'g_${body.hashCode}_${at ?? 0}',
    sender: sender,
    body: body,
    receivedAt: at ?? DateTime.utc(2026, 12, 10, 9).millisecondsSinceEpoch,
    engine: engine,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('ingest', () {
    test('the junk message is stored as a message and as no money at all', () async {
      final Store store = await freshStore();
      expect(await add(store, kJunkBody, sender: kJunkSender, id: 'junk'), isTrue);

      // The message itself is kept: it is the owner's mail and it happened.
      expect(await store.messageCount(), 1);
      // The money is not. This is the row that moved the hero by ₹199.7 crore.
      expect(await store.db.query('transactions'), isEmpty);

      final Map<String, Object?> summary = await store.ledgerSummary();
      expect((summary['cash_net']! as num).toDouble(), 0.0,
          reason: 'the hero must read zero, not −₹1,997,000,000');
      expect(summary['count'], 0);
    });

    test('a single-currency person message is refused too, which needs the sender', () async {
      // The junk row is refused by three guards at once, so it cannot prove that
      // ingest *forwards* the sender. This row can: it is under the ceiling and
      // in one currency, so the parser on the body alone would happily call it a
      // ₹500 debit. Only the sender makes it nothing.
      final Store store = await freshStore();
      await add(store, 'Rs 500.00 spent from your account', sender: '9876543210', id: 'p');
      expect(await store.db.query('transactions'), isEmpty,
          reason: 'a person is not a bank, whatever the body says');
    });

    test('real bank money beside it still lands, in the same run', () async {
      // The guard must not be a blanket refusal: one junk row and one genuine row
      // through the same store, with only the genuine one becoming money.
      final Store store = await freshStore();
      await add(store, kJunkBody, sender: kJunkSender, id: 'junk');
      await add(
        store,
        'Rs 1,499.00 debited from A/c XX4321 on 06-12-26 to VPA swiggy@ybl '
            '(UPI Ref 641233981257). Avl Bal Rs 8,000.00',
        sender: 'AX-ICICIB-S',
        id: 'real',
      );

      final List<Map<String, Object?>> rows = await store.db.query('transactions');
      expect(rows, hasLength(1));
      expect((rows.single['amount']! as num).toDouble(), 1499.0);
      expect(rows.single['direction'], 'debit');

      final Map<String, Object?> summary = await store.ledgerSummary();
      expect((summary['cash_net']! as num).toDouble(), -1499.0,
          reason: 'credits minus debits, with no nine-figure row in it');
    });

    test('a re-sync of the junk message does not resurrect the row', () async {
      // The owner re-syncs from the phone. The message is already stored, so
      // ingest is a no-op; the money must stay absent either way.
      final Store store = await freshStore();
      await add(store, kJunkBody, sender: kJunkSender, id: 'junk');
      final bool again = await add(store, kJunkBody, sender: kJunkSender, id: 'junk');
      expect(again, isFalse);
      expect(await store.db.query('transactions'), isEmpty);
    });

    test('the same body from a bank does produce a row', () async {
      // The mirror of the first test, through the store rather than the parser:
      // the sender is the only difference between the two messages.
      final Store store = await freshStore();
      await add(
        store,
        'Rs 300000.00 spent on ICICI Bank Credit Card XX5005 on 10-12-26. '
            'Avl Limit: INR 1,00,000.00',
        sender: 'AX-ICICIT-S',
        id: 'bank',
      );
      final List<Map<String, Object?>> rows = await store.db.query('transactions');
      expect(rows, hasLength(1));
      expect((rows.single['amount']! as num).toDouble(), 300000.0);
    });
  });
}
