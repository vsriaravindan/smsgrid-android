// Read-only final state on the owner's real backup: tiles, total, the IDFC
// November statement, and what Money's own breakdown now says.
// Run: flutter test tool/card_final_probe.dart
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

  test('final', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final Store store = await Store.open(
        path: '${Directory.systemTemp.path}/fin_${DateTime.now().microsecondsSinceEpoch}.db');
    addTearDown(() async => store.close());
    await store.restorePayload(payload, replaceAll: true);

    final List<Map<String, Object?>> cycles = await store.cardCycles();
    double total = 0;
    for (final Map<String, Object?> r in cycles) {
      final double out = ((r['due_amount'] as num?)?.toDouble() ?? 0) -
          ((r['paid'] as num?)?.toDouble() ?? 0);
      if (out > 0.005) total += out;
      stdout.writeln('TILE ${r['issuer']}|${r['last4']} ${r['cycle_key']} '
          'due=${r['due_amount']} paid=${r['paid']} out=${out.toStringAsFixed(2)}');
    }
    stdout.writeln('TOTAL ${total.toStringAsFixed(2)} tiles=${cycles.length}');

    final List<Map<String, Object?>> idfc = await store.db.rawQuery('''
      SELECT b.cycle_key AS cycle, b.due_amount AS due, b.message_id AS msg,
             (SELECT ROUND(SUM(p.amount),2) FROM card_payments p
               WHERE p.card_id = b.card_id AND p.cycle_key = b.cycle_key) AS paid
        FROM card_bills b JOIN cards c ON c.id = b.card_id
       WHERE c.issuer = 'idfc' ORDER BY cycle
    ''');
    for (final Map<String, Object?> r in idfc) {
      stdout.writeln('IDFC ${r['cycle']} due=${r['due']} paid=${r['paid']} msg=${r['msg']}');
    }

    final List<Map<String, Object?>> kotak =
        await store.db.rawQuery("SELECT * FROM cards WHERE issuer = 'kotak'");
    stdout.writeln('KOTAK CARDS ${kotak.length}');

    final List<Map<String, Object?>> txn = await store.db.rawQuery(
        "SELECT kind, cash_flow, COUNT(*) AS n, ROUND(SUM(amount),2) AS total "
        '  FROM transactions GROUP BY kind, cash_flow ORDER BY kind');
    for (final Map<String, Object?> r in txn) {
      stdout.writeln('TXN ${r['kind']} cash=${r['cash_flow']} n=${r['n']} ${r['total']}');
    }

    final Map<String, Object?> sum = await store.ledgerSummary();
    stdout.writeln('SUMMARY $sum');
    final ({int count, double total})? un = await store.unattributedPayments();
    stdout.writeln('UNATTRIBUTED ${un?.count} ${un?.total}');
    final List<Map<String, Object?>> all =
        await store.db.rawQuery('SELECT COUNT(*) AS n, ROUND(SUM(amount),2) AS t FROM card_payments');
    stdout.writeln('ALL PAYMENTS ${all.first['n']} ${all.first['t']}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
