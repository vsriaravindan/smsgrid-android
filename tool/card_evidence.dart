// Read-only probe: what does each card row's evidence say, and what would the
// attribution rules conclude? Not a *_test.dart file.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('card evidence', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final String dbPath =
        '${Directory.systemTemp.path}/ev_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(() async {
      await store.close();
      try {
        File(dbPath).deleteSync();
      } catch (_) {}
    });
    await store.restorePayload(payload, replaceAll: true);

    final List<Map<String, Object?>> rows = await store.db.rawQuery('''
      SELECT 'bill' AS kind, b.id AS row_id, b.card_id AS card_id, c.issuer AS issuer,
             c.last4 AS card_last4, b.cycle_key AS cycle, b.due_amount AS amount,
             b.message_id AS message_id, m.body AS body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        LEFT JOIN messages m ON m.id = b.message_id
      UNION ALL
      SELECT 'payment', p.id, p.card_id, c.issuer, c.last4, p.cycle_key, p.amount,
             p.message_id, m.body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        LEFT JOIN messages m ON m.id = p.message_id
      ORDER BY card_id, cycle
    ''');

    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Map<String, Object?> r in rows) {
      if (r['card_id'] != 8 || r['kind'] != 'bill') continue;
      final String? body = r['body'] as String?;
      final CardId? seen = body == null ? null : cardOf(body);
      out.add(<String, Object?>{
        'kind': r['kind'],
        'card_id': r['card_id'],
        'issuer': r['issuer'],
        'card_last4': r['card_last4'],
        'cycle': r['cycle'],
        'amount': r['amount'],
        'named_issuer': seen?.issuer,
        'named_last4': seen?.last4,
        'named_label': seen?.label,
        'body': body?.replaceAll(RegExp(r'\s+'), ' ').substring(0, 95.clamp(0, body.length)),
      });
    }
    stdout.writeln('@@EV@@ ${jsonEncode(out)}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
