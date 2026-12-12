// Fresh ingest of the owner's messages, then the Cards screen's own query.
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

  test('fresh ingest cards', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final String dbPath =
        '${Directory.systemTemp.path}/fresh_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(() async {
      await store.close();
      try {
        File(dbPath).deleteSync();
      } catch (_) {}
    });

    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      await store.ingest(
        externalId: 'f_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
    }

    final List<Map<String, Object?>> cycles = await store.cardCycles();
    final List<Map<String, Object?>> cards = await store.db.rawQuery('SELECT * FROM cards ORDER BY id');
    final List<Map<String, Object?>> pays = await store.db.rawQuery('''
      SELECT p.card_id AS card_id, c.issuer AS issuer, c.last4 AS last4, p.amount AS amount,
             p.cycle_key AS cycle, m.body AS body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        LEFT JOIN messages m ON m.id = p.message_id ORDER BY p.card_id, p.cycle_key
    ''');
    final List<Map<String, Object?>> bills = await store.db.rawQuery('''
      SELECT b.card_id, c.issuer, c.last4, b.cycle_key, b.due_amount, m.body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        LEFT JOIN messages m ON m.id = b.message_id ORDER BY b.card_id, b.cycle_key
    ''');

    stdout.writeln('@@FRESH@@ ${jsonEncode(<String, Object?>{
          'cards': cards,
          'cycles': cycles
              .map((Map<String, Object?> r) => <String, Object?>{
                    'id': r['id'],
                    'issuer': r['issuer'],
                    'last4': r['last4'],
                    'cycle': r['cycle_key'],
                    'due': r['due_amount'],
                    'paid': r['paid'],
                    'outstanding': r['outstanding'],
                  })
              .toList(),
          'payments': pays
              .map((Map<String, Object?> r) => <String, Object?>{
                    'card': r['card_id'],
                    'issuer': r['issuer'],
                    'last4': r['last4'],
                    'cycle': r['cycle'],
                    'amount': r['amount'],
                    'body': r['body'] == null
                        ? null
                        : (r['body'] as String).replaceAll(RegExp(r'\s+'), ' '),
                  })
              .toList(),
          'bills': bills
              .map((Map<String, Object?> r) => <String, Object?>{
                    'card': r['card_id'],
                    'issuer': r['issuer'],
                    'last4': r['last4'],
                    'cycle': r['cycle_key'],
                    'due': r['due_amount'],
                    'body': r['body'] == null
                        ? null
                        : (r['body'] as String).replaceAll(RegExp(r'\s+'), ' '),
                  })
              .toList(),
        })}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
