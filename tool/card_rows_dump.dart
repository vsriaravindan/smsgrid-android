// Read-only: every card row with what today's cardOf says about its creator message.
// Run: flutter test tool/card_rows_dump.dart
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

String squash(String? s) => (s ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('dump', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final String dbPath =
        '${Directory.systemTemp.path}/rows_${DateTime.now().microsecondsSinceEpoch}.db';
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
             b.message_id AS message_id, m.id AS live_id, m.body AS body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        LEFT JOIN messages m ON m.id = b.message_id
      UNION ALL
      SELECT 'pay', p.id, p.card_id, c.issuer, c.last4, p.cycle_key, p.amount,
             p.message_id, m.id, m.body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        LEFT JOIN messages m ON m.id = p.message_id
      ORDER BY row_id
    ''');
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Map<String, Object?> r in rows) {
      final String? body = r['body'] as String?;
      final CardId? seen = body == null ? null : cardOf(body);
      out.add(<String, Object?>{
        'kind': r['kind'],
        'row': r['row_id'],
        'card': r['card_id'],
        'stored': '${r['issuer']}|${r['card_last4']}',
        'amount': r['amount'],
        'cycle': r['cycle'],
        'msg': r['message_id'],
        'live': r['live_id'],
        'says': seen?.key,
        'says_null_issuer': seen == null,
        'pay_today': r['kind'] == 'pay' && body != null
            ? (paymentOf(body, nowMs: 0) == null ? 'NO' : 'yes')
            : null,
        'body': body == null ? null : squash(body).substring(0, 100.clamp(0, squash(body).length)),
      });
    }
    stdout.writeln('@@ROWS@@ ${jsonEncode(out)}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
