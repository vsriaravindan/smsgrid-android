// Final state of the card ledger after the fix, from both entry paths.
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

Future<Store> open() async {
  final String path =
      '${Directory.systemTemp.path}/fin_${DateTime.now().microsecondsSinceEpoch}_${_n++}.db';
  return Store.open(path: path);
}

int _n = 0;

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('final card state', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

    Future<List<Map<String, Object?>>> snapshot(Store store) async {
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      final List<Map<String, Object?>> cards = await store.db.rawQuery('''
        SELECT c.id, c.issuer, c.last4,
               (SELECT COUNT(*) FROM card_bills b WHERE b.card_id = c.id) AS bills,
               (SELECT COUNT(*) FROM card_payments p WHERE p.card_id = c.id) AS pays,
               (SELECT COALESCE(SUM(p.amount),0) FROM card_payments p WHERE p.card_id = c.id) AS paid_total
          FROM cards c ORDER BY c.id
      ''');
      return <Map<String, Object?>>[
        <String, Object?>{'kind': 'cycles', 'rows': cycles},
        <String, Object?>{'kind': 'cards', 'rows': cards},
      ];
    }

    // Path A: restore the backup.
    final Store a = await open();
    await a.restorePayload(payload, replaceAll: true);
    final List<Map<String, Object?>> aSnap = await snapshot(a);
    await a.close();

    // Path B: fresh ingest of every message.
    final Store b = await open();
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;
    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      await b.ingest(
        externalId: 'z_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
    }
    final List<Map<String, Object?>> bSnap = await snapshot(b);
    await b.close();

    stdout.writeln('@@FINAL@@ ${jsonEncode(<String, Object?>{
          'restore': aSnap,
          'ingest': bSnap,
        })}');
  }, timeout: const Timeout(Duration(minutes: 6)));
}
