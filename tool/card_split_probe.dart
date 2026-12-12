// Read-only: per-card payment split and idfc 2026-11 arithmetic on both paths.
// Run: flutter test tool/card_split_probe.dart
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

  test('restore split', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final Store store = await Store.open(
        path: '${Directory.systemTemp.path}/sp_r_${DateTime.now().microsecondsSinceEpoch}.db');
    addTearDown(() async => store.close());
    await store.restorePayload(payload, replaceAll: true);
    await dump(store, 'R');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('fresh split', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final Store store = await Store.open(
        path: '${Directory.systemTemp.path}/sp_f_${DateTime.now().microsecondsSinceEpoch}.db');
    addTearDown(() async => store.close());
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
    await dump(store, 'F');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

Future<void> dump(Store store, String tag) async {
  final List<Map<String, Object?>> perCard = await store.db.rawQuery('''
    SELECT c.issuer AS issuer, COALESCE(c.last4, '') AS last4, COUNT(*) AS n,
           ROUND(SUM(p.amount), 2) AS total
      FROM card_payments p JOIN cards c ON c.id = p.card_id
     GROUP BY c.issuer, COALESCE(c.last4, '') ORDER BY c.issuer, last4
  ''');
  final List<Map<String, Object?>> perCardCycle = await store.db.rawQuery('''
    SELECT c.issuer AS issuer, COALESCE(c.last4, '') AS last4, p.cycle_key AS cycle,
           COUNT(*) AS n, ROUND(SUM(p.amount), 2) AS total
      FROM card_payments p JOIN cards c ON c.id = p.card_id
     GROUP BY c.issuer, COALESCE(c.last4, ''), p.cycle_key ORDER BY 1,2,3
  ''');
  final List<Map<String, Object?>> idfc = await store.db.rawQuery('''
    SELECT c.issuer AS issuer, COALESCE(c.last4,'') AS last4, b.cycle_key AS cycle,
           b.due_amount AS due,
           (SELECT ROUND(SUM(p.amount),2) FROM card_payments p
             WHERE p.card_id = b.card_id AND p.cycle_key = b.cycle_key) AS paid
      FROM card_bills b JOIN cards c ON c.id = b.card_id
     WHERE c.issuer = 'idfc'
  ''');
  final List<Map<String, Object?>> bills = await store.db.rawQuery('''
    SELECT c.issuer AS issuer, COALESCE(c.last4,'') AS last4, b.cycle_key AS cycle,
           b.due_amount AS due, b.message_id AS msg
      FROM card_bills b JOIN cards c ON c.id = b.card_id ORDER BY 1,2,3
  ''');
  stdout.writeln('@@$tag-CARDS@@ ${jsonEncode(perCard)}');
  stdout.writeln('@@$tag-CYCLES@@ ${jsonEncode(perCardCycle)}');
  stdout.writeln('@@$tag-IDFC@@ ${jsonEncode(idfc)}');
  stdout.writeln('@@$tag-BILLS@@ ${jsonEncode(bills)}');
}
