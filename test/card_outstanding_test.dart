/// What a card row leads with, against real SQLite.
///
/// Two figures on one tile have to agree. The list printed `Bill settled` over a
/// card that still owed its whole bill, because the SQL computed outstanding as
/// `COALESCE(due - paid, 0)` — with no repayment row at all, `due - NULL` is NULL
/// and the coalesce turned "nothing has been paid" into "nothing is owed". Every
/// unpaid card in the app read as settled, which is the most expensive lie this
/// screen could tell: the one tile meant to stop someone missing a payment said
/// there was nothing to pay.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';

late RulesEngine engine;

Future<Store> freshStore() async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  addTearDown(store.close);
  return store;
}

Future<bool> add(Store store, String body, {String sender = 'AD-ICICIB', int? at, String? id}) {
  return store.ingest(
    externalId: id ?? 'x_${body.hashCode}_${at ?? 0}',
    sender: sender,
    body: body,
    receivedAt: at ?? DateTime.utc(2026, 12, 1).millisecondsSinceEpoch,
    engine: engine,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  const String bill = 'Your ICICI Bank Credit Card XX5005 total amount due is '
      'Rs.60,000 due date 25-12-2026.';

  test('a bill nobody has paid is outstanding in full, not settled', () async {
    final Store s = await freshStore();
    final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
    await add(s, bill, at: at, id: 'bill');

    final Map<String, Object?> row = (await s.cardCycles()).single;
    expect((row['paid'] as num?)?.toDouble(), 0.0);
    expect((row['outstanding'] as num).toDouble(), 60000.0,
        reason: 'no repayment is not the same as no debt');
    expect(isSettledRow(row), isFalse);
    expect(cardHeadline(row, at), contains('60,000'));
  });

  test('a bill paid in full is settled and says so', () async {
    final Store s = await freshStore();
    final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
    await add(s, bill, at: at, id: 'bill');
    await add(
      s,
      'Payment of Rs 60,000.00 received on your ICICI Credit Card XX5005.',
      sender: 'AD-ICICIB',
      at: at + 86400000,
      id: 'pay',
    );

    final Map<String, Object?> row = (await s.cardCycles()).single;
    expect((row['paid'] as num).toDouble(), 60000.0);
    expect((row['outstanding'] as num).toDouble(), 0.0);
    expect(isSettledRow(row), isTrue);
    expect(cardHeadline(row, at + 86400000), 'Bill settled');
  });

  test('a part payment leaves the rest outstanding', () async {
    final Store s = await freshStore();
    final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
    await add(s, bill, at: at, id: 'bill');
    await add(
      s,
      'Payment of Rs 20,000.00 received on your ICICI Credit Card XX5005.',
      sender: 'AD-ICICIB',
      at: at + 86400000,
      id: 'pay',
    );

    final Map<String, Object?> row = (await s.cardCycles()).single;
    expect((row['outstanding'] as num).toDouble(), 40000.0);
    expect(isSettledRow(row), isFalse);
    expect(cardHeadline(row, at + 86400000), contains('40,000'));
  });
}
