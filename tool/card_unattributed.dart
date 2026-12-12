// Which messages produced the remaining unattributed rows, and what do they name?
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

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('unattributed rows', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final String dbPath =
        '${Directory.systemTemp.path}/un_${DateTime.now().microsecondsSinceEpoch}.db';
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
        externalId: 'u_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
    }
    final List<Map<String, Object?>> rows = await store.db.rawQuery('''
      SELECT 'bill' AS kind, b.card_id AS card_id, c.issuer AS issuer, c.last4 AS last4,
             b.cycle_key AS cycle, b.due_amount AS amount, m.body AS body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        LEFT JOIN messages m ON m.id = b.message_id
      UNION ALL
      SELECT 'payment', p.card_id, c.issuer, c.last4, p.cycle_key, p.amount, m.body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        LEFT JOIN messages m ON m.id = p.message_id
    ''');
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Map<String, Object?> r in rows) {
      final String? body = r['body'] as String?;
      final CardId? seen = body == null ? null : cardOf(body);
      out.add(<String, Object?>{
        'kind': r['kind'],
        'card': r['card_id'],
        'issuer': r['issuer'],
        'last4': r['last4'],
        'cycle': r['cycle'],
        'amount': r['amount'],
        'named': seen?.last4,
        'body': body?.replaceAll(RegExp(r'\s+'), ' '),
      });
    }
    stdout.writeln('@@UN@@ ${jsonEncode(out)}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
