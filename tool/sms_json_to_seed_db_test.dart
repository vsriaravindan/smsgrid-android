/// Restore an SMSGrid JSON message export into a fresh SQLite database the
/// same way the app's Import does (Store.importMessages), for emulator shots.
/// Reads JSON_PATH and writes DB_OUT; never commits the export itself.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_export.dart';
import 'package:smsgrid/src/data/store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('restore exported messages to a seed database', () async {
    final String jsonPath = Platform.environment['JSON_PATH'] ?? '';
    final String dbOut = Platform.environment['DB_OUT'] ?? '';
    if (jsonPath.isEmpty || dbOut.isEmpty) fail('JSON_PATH and DB_OUT required');
    for (final String suffix in <String>['', '-wal', '-shm']) {
      final File f = File('$dbOut$suffix');
      if (f.existsSync()) f.deleteSync();
    }
    final SmsImportBundle bundle =
        parseSmsImport(File(jsonPath).readAsStringSync());
    final RulesEngine engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
    final Store store = await Store.open(path: dbOut);
    final SmsImportResult result =
        await store.importMessages(bundle.messages, engine: engine);
    final List<Map<String, Object?>> counts = await store.db.rawQuery('''
      SELECT (SELECT COUNT(*) FROM messages) AS messages,
             (SELECT COUNT(*) FROM transactions) AS transactions,
             (SELECT COUNT(*) FROM reminders) AS reminders,
             (SELECT COUNT(*) FROM codes) AS codes,
             (SELECT COUNT(*) FROM card_payments) AS card_payments
    ''');
    // ignore: avoid_print
    print('imported=${result.imported} skipped=${result.skipped} '
        'transactions=${result.transactionsAdded} reminders=${result.remindersAdded} '
        'codes=${result.codesAdded} totals=${counts.first}');
    expect(result.imported, greaterThan(0));
    await store.db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    await store.close();
    expect(File(dbOut).existsSync(), isTrue);
  });
}
