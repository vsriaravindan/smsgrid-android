// Read-only what-if: apply the four intended repairs as SQL against the restored
// backup and print the tiles and total the owner would then see. Nothing is
// written to the corpus; this is a measurement of the planned end state.
//
// Run: flutter test tool/card_whatif_probe.dart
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

  test('what-if', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final Store store = await Store.open(
        path: '${Directory.systemTemp.path}/wi_${DateTime.now().microsecondsSinceEpoch}.db');
    addTearDown(() async => store.close());
    await store.restorePayload(payload, replaceAll: true);

    Future<void> report(String tag) async {
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      double total = 0;
      final List<String> lines = <String>[];
      for (final Map<String, Object?> r in cycles) {
        final double? due = (r['due_amount'] as num?)?.toDouble();
        final double paid = (r['paid'] as num?)?.toDouble() ?? 0;
        final double out = (r['outstanding'] as num?)?.toDouble() ?? 0;
        if (out > 0.005) total += out;
        lines.add('${r['issuer']}|${r['last4']}|${r['cycle_key']} '
            'due=$due paid=$paid out=$out');
      }
      stdout.writeln('@@$tag@@ total=${total.toStringAsFixed(2)} tiles=${lines.length}');
      for (final String l in lines) {
        stdout.writeln('   $l');
      }
    }

    await report('BEFORE');

    // D4: the row msg 688 wrote belongs to IDFC, not Kotak. idfc|0798 already
    // holds that statement for 2026-11, so this is an echo of it and goes.
    final List<Map<String, Object?>> kotakBill = await store.db.rawQuery(
        "SELECT b.id FROM card_bills b JOIN cards c ON c.id = b.card_id "
        "WHERE c.issuer = 'kotak' AND b.message_id = 688");
    for (final Map<String, Object?> r in kotakBill) {
      await store.db.delete('card_bills',
          where: 'id = ?', whereArgs: <Object?>[r['id']]);
    }

    // D5: the three Kotak DEBIT spend alerts are not repayments.
    final int d5 = await store.db.rawDelete(
        'DELETE FROM card_payments WHERE card_id = ('
        "  SELECT id FROM cards WHERE issuer = 'kotak' AND last4 = '7683')");
    stdout.writeln('D5 removed $d5 payment rows');

    // D6: the bill payment that did not go through (msg 554).
    final int d6 = await store.db
        .rawDelete('DELETE FROM card_payments WHERE message_id = 554');
    stdout.writeln('D6 removed $d6 payment rows');

    // Empty card rows disappear, as the repair already does on restore.
    await store.db.rawDelete('''
      DELETE FROM cards
       WHERE id NOT IN (SELECT card_id FROM card_bills)
         AND id NOT IN (SELECT card_id FROM card_payments)
    ''');

    await report('AFTER');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
