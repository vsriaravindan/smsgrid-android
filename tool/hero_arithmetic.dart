// The hero arithmetic, measured on the corpus through the shipped queries.
//
// Run: flutter test tool/hero_arithmetic.dart
//
// Deliberately NOT a *_test.dart file: `flutter test` must not run it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('hero arithmetic', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final String dbPath =
        '${Directory.systemTemp.path}/hero_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(store.close);

    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      await store.ingest(
        externalId: 'h_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
    }

    // Make the junk message live, as it is on a fresh install: the owner hit
    // "hide" on it after seeing the wrong number, and the backup recorded that.
    // Un-hiding it is what re-creates the reported hero.
    await store.db.rawUpdate(
      "UPDATE messages SET deleted = 0 WHERE body LIKE '%sghkkbcrty%'",
    );

    Future<Map<String, Object?>> one(String sql, [List<Object?> args = const <Object?>[]]) async =>
        (await store.db.rawQuery(sql, args)).first;

    final String live =
        'm.deleted = 0 AND m.blocked = 0 AND m.direction <> \'out\'';

    final Map<String, Object?> naive = await one('''
      SELECT COUNT(*) AS n,
             COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE 0 END), 0) AS credit,
             COALESCE(SUM(CASE WHEN t.direction = 'debit'  THEN t.amount ELSE 0 END), 0) AS debit,
             COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE -t.amount END), 0) AS net
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live
    ''');
    final Map<String, Object?> hero = await one('''
      SELECT COUNT(*) AS n,
             COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount
                               ELSE -t.amount END), 0) AS net
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live AND t.cash_flow = 1
    ''');
    final Map<String, Object?> excluded = await one('''
      SELECT COUNT(*) AS n,
             COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE 0 END), 0) AS credit,
             COALESCE(SUM(CASE WHEN t.direction = 'debit'  THEN t.amount ELSE 0 END), 0) AS debit,
             COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE -t.amount END), 0) AS net
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live AND t.cash_flow = 0
    ''');
    final List<Map<String, Object?>> byKind = await store.db.rawQuery('''
      SELECT t.kind AS kind, t.direction AS direction, t.cash_flow AS cash_flow,
             COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live
       GROUP BY t.kind, t.direction, t.cash_flow
       ORDER BY total DESC
    ''');
    final List<Map<String, Object?>> junk = await store.db.rawQuery('''
      SELECT t.amount AS amount, t.direction AS direction, t.cash_flow AS cash_flow,
             m.sender AS sender, m.deleted AS deleted
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE m.body LIKE '%sghkkbcrty%'
    ''');
    final Map<String, Object?> noJunk = await one('''
      SELECT COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE -t.amount END), 0) AS net
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live AND m.body NOT LIKE '%sghkkbcrty%'
    ''');
    final Map<String, Object?> heroNoJunk = await one('''
      SELECT COALESCE(SUM(CASE WHEN t.direction = 'credit' THEN t.amount ELSE -t.amount END), 0) AS net
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE $live AND t.cash_flow = 1 AND m.body NOT LIKE '%sghkkbcrty%'
    ''');
    final Map<String, Object?> summary = await store.ledgerSummary();

    stdout.writeln(jsonEncode(<String, Object?>{
      'naive_all_rows': naive,
      'hero_cash_flow_1': hero,
      'excluded_cash_flow_0': excluded,
      'junk_row': junk.isEmpty ? 'ABSENT (the guard removed it)' : junk.single,
      'naive_without_junk': noJunk['net'],
      'hero_without_junk': heroNoJunk['net'],
      'store_cash_net': summary['cash_net'],
      'by_kind': byKind,
    }));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
