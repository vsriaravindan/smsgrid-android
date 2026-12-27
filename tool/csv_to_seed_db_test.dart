/// Builds an SMSGrid SQLite database from a `transactionsCsv` export.
///
/// Used by the Real Data Shot workflow to load an owner's exported CSV into an
/// emulator without ever committing the data to the repository. The export is
/// transaction rows only (no SMS bodies, reminders or card bills), so each row
/// becomes a transaction plus an archived synthetic message row that the Money
/// queries can join; the inbox stays untouched.
///
///     CSV_PATH=/tmp/export.csv DB_OUT=/tmp/seeded.db \
///       flutter test tool/csv_to_seed_db_test.dart
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/data/store.dart';

List<List<String>> parseCsv(String text) {
  final List<List<String>> rows = <List<String>>[];
  List<String> row = <String>[];
  final StringBuffer cell = StringBuffer();
  bool quoted = false;
  for (int i = 0; i < text.length; i++) {
    final String ch = text[i];
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        cell.write(ch);
      }
    } else if (ch == '"') {
      quoted = true;
    } else if (ch == ',') {
      row.add(cell.toString());
      cell.clear();
    } else if (ch == '\n') {
      row.add(cell.toString());
      cell.clear();
      if (row.length > 1 || row.first.isNotEmpty) rows.add(row);
      row = <String>[];
    } else if (ch != '\r') {
      cell.write(ch);
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  return rows;
}

double? _d(String s) => s.trim().isEmpty ? null : double.tryParse(s.trim());
int _i(String s) => int.tryParse(s.trim()) ?? 0;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('seed database from export', () async {
    final String csvPath = Platform.environment['CSV_PATH'] ?? '';
    final String dbOut = Platform.environment['DB_OUT'] ?? '';
    if (csvPath.isEmpty || dbOut.isEmpty) {
      fail('CSV_PATH and DB_OUT are required');
    }
    final File out = File(dbOut);
    for (final String suffix in <String>['', '-wal', '-shm']) {
      final File f = File('$dbOut$suffix');
      if (f.existsSync()) f.deleteSync();
    }
    final List<List<String>> rows = parseCsv(File(csvPath).readAsStringSync());
    expect(rows.length, greaterThan(1), reason: 'CSV has no data rows');
    final Map<String, int> idx = <String, int>{
      for (int i = 0; i < rows.first.length; i++) rows.first[i].trim(): i,
    };
    String col(List<String> r, String name) {
      final int? at = idx[name];
      if (at == null || at >= r.length) return '';
      return r[at];
    }

    final Store store = await Store.open(path: dbOut);
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.db.transaction((txn) async {
      final int threadId = await txn.insert('threads', <String, Object?>{
        'address': 'imported-csv',
        'name': 'CSV export',
        'last_at': now,
        'category': 'transaction',
        'muted': 0,
        'archived': 0,
        'blocked': 0,
        'created_at': now,
        'thread_key': 'imported-csv',
      });
      int n = 0;
      for (int i = 1; i < rows.length; i++) {
        final List<String> r = rows[i];
        if (r.isEmpty || r.every((String c) => c.trim().isEmpty)) continue;
        final String dateRaw = col(r, 'date');
        final DateTime? dt = DateTime.tryParse(dateRaw);
        final int at = dt?.millisecondsSinceEpoch ?? now;
        final String direction = col(r, 'direction').trim();
        final String kind = col(r, 'kind').trim();
        final double amount = _d(col(r, 'amount')) ?? 0;
        final String merchant = col(r, 'merchant').trim();
        final String source = col(r, 'source').trim();
        final String body =
            '${direction == 'credit' ? 'Credit' : 'Debit'} of INR '
            '${col(r, 'amount').trim()}${merchant.isEmpty ? '' : ' at $merchant'}'
            '${col(r, 'kind').trim().isEmpty ? '' : ' · ${col(r, 'kind').trim()}'}';
        final int messageId = await txn.insert('messages', <String, Object?>{
          'external_id': 'csv_$i',
          'thread_id': threadId,
          'thread_key': 'imported-csv',
          'sender': source,
          'body': body,
          'received_at': at,
          'direction': 'in',
          'category': 'transaction',
          'confidence': 1.0,
          'starred': 0,
          'read': i % 4 == 0 ? 0 : 1,
          'archived': 0,
          'blocked': 0,
          'deleted': 0,
          'created_at': now,
          'rank_tier': 3,
        });
        final String account = col(r, 'account').trim();
        final String bank = col(r, 'bank').trim();
        final String currency = col(r, 'currency').trim();
        await txn.insert('transactions', <String, Object?>{
          'message_id': messageId,
          'direction': direction,
          'kind': kind,
          'instrument': col(r, 'instrument').trim(),
          'amount': amount,
          'currency': currency.isEmpty ? 'INR' : currency,
          'account': account.isEmpty ? null : account,
          'bank': bank.isEmpty ? null : bank,
          'merchant': merchant.isEmpty ? null : merchant,
          'category': col(r, 'category').trim(),
          'balance': _d(col(r, 'balance')),
          'available_limit': _d(col(r, 'available_limit')),
          'due_amount': _d(col(r, 'due_amount')),
          'occurred_at': at,
          'cash_flow': _i(col(r, 'cash_flow')),
          'manual': 1,
          'excluded': 0,
        });
        n++;
      }
      // The column list above is schema-checked by SQLite; count is checked here.
      expect(n, greaterThan(0));
    });
    await store.db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    final List<Map<String, Object?>> count =
        await store.db.rawQuery('SELECT COUNT(*) AS n FROM transactions');
    // ignore: avoid_print
    print('seeded ${count.first['n']} transactions into $dbOut');
    await store.close();
    expect(out.existsSync(), isTrue);
    expect(out.lengthSync(), greaterThan(1024));
  });
}
