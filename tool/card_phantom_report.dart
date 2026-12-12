// Reproduce the phantom-card defect on the owner's real backup.
//
// Run: flutter test tool/card_phantom_report.dart
// Deliberately NOT a *_test.dart file: `flutter test` must not run it.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('phantom card report', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final String dbPath =
        '${Directory.systemTemp.path}/phantom_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(() async {
      await store.close();
      try {
        File(dbPath).deleteSync();
      } catch (_) {}
    });

    final Map<String, int> restored =
        await store.restorePayload(payload, replaceAll: true);

    final List<Map<String, Object?>> cards = await store.db.rawQuery('''
      SELECT c.id AS id, c.issuer AS issuer, c.last4 AS last4, c.label AS label,
             (SELECT COUNT(*) FROM card_bills b WHERE b.card_id = c.id) AS bills,
             (SELECT COALESCE(SUM(b.due_amount), 0) FROM card_bills b WHERE b.card_id = c.id) AS due,
             (SELECT COUNT(*) FROM card_payments p WHERE p.card_id = c.id) AS payments,
             (SELECT COALESCE(SUM(p.amount), 0) FROM card_payments p WHERE p.card_id = c.id) AS paid
        FROM cards c ORDER BY c.id ASC
    ''');

    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Map<String, Object?> c in cards) {
      final double due = (c['due']! as num).toDouble();
      final double paid = (c['paid']! as num).toDouble();
      out.add(<String, Object?>{
        'id': c['id'],
        'issuer': c['issuer'],
        'last4': c['last4'],
        'bills': c['bills'],
        'due': due,
        'payments': c['payments'],
        'paid': paid,
        'outstanding': double.parse((due - paid).toStringAsFixed(2)),
      });
    }

    final List<Map<String, Object?>> bills = await store.db.rawQuery('''
      SELECT c.id AS card_id, c.issuer AS issuer, c.last4 AS last4,
             b.cycle_key AS cycle_key, b.due_amount AS due_amount, b.message_id AS message_id,
             m.sender AS sender, m.body AS body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        LEFT JOIN messages m ON m.id = b.message_id
       ORDER BY b.cycle_key
    ''');
    final List<Map<String, Object?>> pays = await store.db.rawQuery('''
      SELECT c.id AS card_id, c.issuer AS issuer, c.last4 AS last4,
             p.amount AS amount, p.paid_at AS paid_at, p.message_id AS message_id,
             m.sender AS sender, m.body AS body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        LEFT JOIN messages m ON m.id = p.message_id
       ORDER BY p.cash_at
    ''');

    // The same rows the Cards screen draws, through the shipped query.
    final List<Map<String, Object?>> cycles = await store.cardCycles();

    stdout.writeln('@@RESTORED@@ ${jsonEncode(restored)}');
    stdout.writeln('@@CYCLES@@ ${jsonEncode(cycles.map((Map<String, Object?> r) => <String, Object?>{
          'id': r['id'],
          'issuer': r['issuer'],
          'last4': r['last4'],
          'cycle': r['cycle_key'],
          'due': r['due_amount'],
          'paid': r['paid'],
          'outstanding': r['outstanding'],
        }).toList())}');
    stdout.writeln('@@CARDS@@ ${jsonEncode(out)}');
    stdout.writeln('@@BILLS@@ ${jsonEncode(bills)}');
    stdout.writeln('@@PAYMENTS@@ ${jsonEncode(pays)}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
