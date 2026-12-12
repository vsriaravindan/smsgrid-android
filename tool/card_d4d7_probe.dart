// Read-only probe for D4-D7: what the backup's stored rows claim versus what
// today's rules say about the message that wrote each row.
//
// Run: flutter test tool/card_d4d7_probe.dart
// Deliberately NOT a *_test.dart file: `flutter test` must not run it.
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

String squash(String? s) => (s ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('restore path', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final String dbPath =
        '${Directory.systemTemp.path}/d4d7_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(() async {
      await store.close();
      try {
        File(dbPath).deleteSync();
      } catch (_) {}
    });
    await store.restorePayload(payload, replaceAll: true);
    await dump(store, 'RESTORE');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('fresh path', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final String dbPath =
        '${Directory.systemTemp.path}/d4d7f_${DateTime.now().microsecondsSinceEpoch}.db';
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
        direction: (m['direction'] ?? 'in') as String,
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
    }
    await dump(store, 'FRESH');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

Future<void> dump(Store store, String tag) async {
  final List<Map<String, Object?>> cards = await store.db.rawQuery(
      'SELECT id, issuer, last4, label FROM cards ORDER BY id');
  final List<Map<String, Object?>> cycles = await store.cardCycles();
  double total = 0;
  final List<Map<String, Object?>> tiles = <Map<String, Object?>>[];
  for (final Map<String, Object?> r in cycles) {
    final double o = (r['outstanding'] as num?)?.toDouble() ?? 0;
    if (o > 0.005) total += o;
    tiles.add(<String, Object?>{
      'card': r['id'],
      'issuer': r['issuer'],
      'last4': r['last4'],
      'cycle': r['cycle_key'],
      'due': r['due_amount'],
      'paid': r['paid'],
      'out': r['outstanding'],
    });
  }
  stdout.writeln('@@$tag-TILES@@ ${jsonEncode(tiles)}');
  stdout.writeln('@@$tag-TOTAL@@ ${total.toStringAsFixed(2)}');

  final List<Map<String, Object?>> rows = await store.db.rawQuery('''
    SELECT 'bill' AS kind, b.id AS row_id, b.card_id AS card_id, c.issuer AS issuer,
           c.last4 AS card_last4, b.cycle_key AS cycle, b.due_amount AS amount,
           b.message_id AS message_id, m.body AS body
      FROM card_bills b JOIN cards c ON c.id = b.card_id
      LEFT JOIN messages m ON m.id = b.message_id
    UNION ALL
    SELECT 'pay', p.id, p.card_id, c.issuer, c.last4, p.cycle_key, p.amount,
           p.message_id, m.body
      FROM card_payments p JOIN cards c ON c.id = p.card_id
      LEFT JOIN messages m ON m.id = p.message_id
    ORDER BY card_id, cycle, kind
  ''');
  final List<Map<String, Object?>> bad = <Map<String, Object?>>[];
  for (final Map<String, Object?> r in rows) {
    final String? body = r['body'] as String?;
    if (body == null) continue;
    final CardId? seen = cardOf(body);
    if (seen == null) {
      bad.add(<String, Object?>{'why': 'cardOf null', 'row': r['row_id'], 'body': squash(body)});
      continue;
    }
    if (seen.issuer != r['issuer']) {
      bad.add(<String, Object?>{
        'why': 'issuer',
        'kind': r['kind'],
        'row': r['row_id'],
        'card': r['card_id'],
        'stored': '${r['issuer']}|${r['card_last4']}',
        'says': seen.key,
        'amount': r['amount'],
        'body': squash(body).substring(0, 120.clamp(0, squash(body).length)),
      });
    }
    if (r['kind'] == 'pay') {
      final PaymentNotice? p = paymentOf(body, nowMs: 0);
      if (p == null) {
        bad.add(<String, Object?>{
          'why': 'stored payment is not one today',
          'kind': r['kind'],
          'row': r['row_id'],
          'card': r['card_id'],
          'amount': r['amount'],
          'body': squash(body).substring(0, 120.clamp(0, squash(body).length)),
        });
      }
    }
  }
  stdout.writeln('@@$tag-BAD@@ ${jsonEncode(bad)}');
  stdout.writeln('@@$tag-CARDS@@ ${jsonEncode(cards)}');
}
