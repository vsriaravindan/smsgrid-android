// Corpus harness for the money-sender guard — the owner's real backup ingested
// through the real store, not a summary of it.
//
// Run: flutter test tool/money_guard_report.dart
//
// Deliberately NOT a *_test.dart file: `flutter test` must not run it (it takes
// about a minute and its numbers move with the corpus).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/money.dart' as money;
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('money guard report', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final Map<String, dynamic> tables = payload['tables'] as Map<String, dynamic>;
    final List<dynamic> messages = tables['messages'] as List<dynamic>;
    // The backup's own money rows: what the *shipped* build stored, which is the
    // baseline every number below is compared against.
    final List<dynamic> backupRows = tables['transactions'] as List<dynamic>;
    final Map<int, Map<String, dynamic>> msgById = <int, Map<String, dynamic>>{
      for (final dynamic m in messages)
        ((m as Map<String, dynamic>)['id'] as num).toInt(): m,
    };
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

    final String dbPath =
        '${Directory.systemTemp.path}/guard_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);
    addTearDown(store.close);

    int ingested = 0;
    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      final bool ok = await store.ingest(
        externalId: 'corpus_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
      if (ok) ingested++;
    }

    final List<Map<String, Object?>> fresh = await store.db.rawQuery('''
      SELECT t.id AS id, t.message_id AS message_id, t.direction AS direction,
             t.kind AS kind, t.amount AS amount, t.cash_flow AS cash_flow,
             m.sender AS sender, m.body AS body, m.deleted AS deleted,
             m.blocked AS blocked, m.direction AS msg_direction
        FROM transactions t JOIN messages m ON m.id = t.message_id
    ''');
    final int freshCount = fresh.length;
    final int backupCount = backupRows.length;

    // Which backup rows (by message) have no fresh counterpart — the rows the
    // guard removed — and which are new.
    final Set<int> freshMsgIds =
        fresh.map((Map<String, Object?> r) => (r['message_id']! as num).toInt()).toSet();
    final Set<int> backupMsgIds = backupRows
        .map((dynamic r) => ((r as Map<String, dynamic>)['message_id'] as num).toInt())
        .toSet();
    final List<int> removed = backupMsgIds.difference(freshMsgIds).toList();
    final List<int> added = freshMsgIds.difference(backupMsgIds).toList();

    final Map<String, Object?> report = <String, Object?>{};
    report['schema'] = await store.db.getVersion();
    report['ingested'] = ingested;
    report['messages'] = messages.length;
    report['transactions_backup'] = backupCount;
    report['transactions_fresh'] = freshCount;
    report['removed'] = removed.length;
    report['added'] = added.length;

    double sumOf(Iterable<Map<String, Object?>> rows, {required bool signed}) =>
        rows.fold<double>(0, (double a, Map<String, Object?> r) {
          final double v = (r['amount']! as num).toDouble();
          return a + (signed && r['direction'] == 'debit' ? -v : v);
        });
    String r2(double v) => v.toStringAsFixed(2);

    final List<Map<String, Object?>> live = fresh
        .where((Map<String, Object?> r) =>
            ((r['deleted'] as num?) ?? 0) == 0 &&
            ((r['blocked'] as num?) ?? 0) == 0 &&
            r['msg_direction'] != 'out')
        .toList();
    final List<Map<String, Object?>> heroRows =
        live.where((Map<String, Object?> r) => ((r['cash_flow'] as num?) ?? 0) == 1).toList();

    final List<Map<String, Object?>> backupLive = <Map<String, Object?>>[
      for (final dynamic raw in backupRows)
        if (((msgById[((raw as Map<String, dynamic>)['message_id'] as num).toInt()]?['deleted']
                    as num?) ?? 0) == 0 &&
            ((msgById[(raw['message_id'] as num).toInt()]?['blocked'] as num?) ?? 0) == 0 &&
            msgById[(raw['message_id'] as num).toInt()]?['direction'] != 'out')
          raw as Map<String, Object?>,
    ];
    final List<Map<String, Object?>> backupHero = backupLive
        .where((Map<String, Object?> r) => ((r['cash_flow'] as num?) ?? 0) == 1)
        .toList();

    report['naive_backup'] = r2(sumOf(backupLive, signed: true));
    report['naive_fresh'] = r2(sumOf(live, signed: true));
    report['hero_backup_cash_flow_sign'] =
        r2(backupHero.fold<double>(0, (double a, Map<String, Object?> r) {
      final double v = (r['amount']! as num).toDouble();
      return a + (r['direction'] == 'credit' ? v : -v);
    }));
    report['hero_fresh_cash_flow_sign'] =
        r2(heroRows.fold<double>(0, (double a, Map<String, Object?> r) {
      final double v = (r['amount']! as num).toDouble();
      return a + (r['direction'] == 'credit' ? v : -v);
    }));

    final Map<String, Object?> summary = await store.ledgerSummary();
    report['store_ledgerSummary_cash_net'] = r2((summary['cash_net']! as num).toDouble());
    report['store_ledgerSummary_debit'] = r2((summary['debit']! as num).toDouble());
    report['store_ledgerSummary_credit'] = r2((summary['credit']! as num).toDouble());

    // The exact rows the guard removed, by sender and amount, so nothing is
    // dropped silently.
    final List<Map<String, Object?>> removedRows = backupRows
        .cast<Map<String, dynamic>>()
        .where((Map<String, dynamic> r) =>
            removed.contains((r['message_id'] as num).toInt()))
        .toList();
    double removedDebit = 0;
    double removedCredit = 0;
    for (final Map<String, dynamic> r in removedRows) {
      final double v = (r['amount'] as num).toDouble();
      if (r['direction'] == 'credit') {
        removedCredit += v;
      } else {
        removedDebit += v;
      }
    }
    report['removed_debit'] = r2(removedDebit);
    report['removed_credit'] = r2(removedCredit);
    report['removed_by_sender'] = <String, int>{};
    final Map<String, int> bySender = <String, int>{};
    for (final Map<String, dynamic> r in removedRows) {
      final String s = (msgById[(r['message_id'] as num).toInt()]?['sender'] ?? '') as String;
      bySender[s] = (bySender[s] ?? 0) + 1;
    }
    report['removed_by_sender'] = bySender;
    report['removed_sample'] = removedRows
        .take(40)
        .map((Map<String, dynamic> r) => <String, Object?>{
              'sender': msgById[(r['message_id'] as num).toInt()]?['sender'],
              'amount': r['amount'],
              'direction': r['direction'],
              'body': '${msgById[(r['message_id'] as num).toInt()]?['body']}'
                  .replaceAll(RegExp(r'\s+'), ' ')
                  .padRight(1)
                  .substring(
                      0,
                      '${msgById[(r['message_id'] as num).toInt()]?['body']}'
                          .replaceAll(RegExp(r'\s+'), ' ')
                          .length
                          .clamp(0, 72)),
            })
        .toList();

    // A per-brand check straight through the parser, with the amounts the backup
    // stored: every brand must still yield the same amount.
    final Map<int, double> backupAmount = <int, double>{
      for (final dynamic raw in backupRows)
        ((raw as Map<String, dynamic>)['message_id'] as num).toInt():
            (raw['amount'] as num).toDouble(),
    };
    int brandChecked = 0;
    final List<String> brandMismatch = <String>[];
    for (final MapEntry<int, Map<String, dynamic>> e in msgById.entries) {
      final String sender = (e.value['sender'] ?? '') as String;
      final String body = (e.value['body'] ?? '') as String;
      final double? expected = backupAmount[e.key];
      if (expected == null) continue;
      final money.Transaction? parsed = money.extractTransaction(
        body,
        nowMs: (e.value['received_at'] as num).toInt(),
        sender: sender,
      );
      if (parsed == null) {
        brandMismatch.add('$sender: now nothing (was $expected)');
      } else if (parsed.amount != expected) {
        brandMismatch.add('$sender: ${parsed.amount} != $expected');
      }
      brandChecked++;
    }
    report['money_rows_reparsed'] = brandChecked;
    report['money_rows_changed'] = brandMismatch.length;
    report['money_rows_changed_sample'] = brandMismatch.take(40).toList();

    // The junk line, end to end through ingest.
    final List<Map<String, Object?>> junk = await store.db.rawQuery(
      "SELECT m.id AS id, m.deleted AS deleted, t.id AS tx_id FROM messages m "
      "LEFT JOIN transactions t ON t.message_id = m.id WHERE m.body LIKE '%sghkkbcrty%'",
    );
    report['junk_message'] = junk.map((Map<String, Object?> r) => r).toList();

    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
