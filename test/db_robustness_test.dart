/// Database robustness: concurrent-writer timeout, the inbox ordering index and
/// its v16 → v17 migration, and the query plan that index exists for.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

Future<Set<String>> _indexNames(Store store) async {
  final List<Map<String, Object?>> rows = await store.db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'messages'",
  );
  return <String>{for (final Map<String, Object?> r in rows) '${r['name']}'};
}

String _planText(List<Map<String, Object?>> rows) =>
    rows.map((Map<String, Object?> r) => '${r['detail']}').join(' | ');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RulesEngine engine;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  test('open waits for a concurrent writer and uses the inbox ordering index', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_db_robust_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/r.db');
    addTearDown(store.close);
    await store.ingest(
      externalId: 'm1',
      sender: 'VM-HDFCBK',
      body: 'Rs 100 debited from A/c XX4321 at SWIGGY. Avl Bal INR 500.',
      receivedAt: DateTime.now().millisecondsSinceEpoch,
      engine: engine,
    );

    final List<Map<String, Object?>> timeout =
        await store.db.rawQuery('PRAGMA busy_timeout');
    expect(
      ((timeout.first.values.first as num?) ?? 0).toInt(),
      5000,
      reason: 'background ingest / receivers write concurrently; a zero timeout drops writes',
    );

    expect(await _indexNames(store), contains('idx_messages_live_order'));
    expect(await store.db.getVersion(), kSchemaVersion);

    // The exact shape of the inbox's first page: WHERE live + not archived,
    // ORDER BY received_at DESC, id DESC LIMIT 60. It must stream from the index
    // instead of scanning every live message and sorting them in a temp b-tree.
    final List<Map<String, Object?>> plan = await store.db.rawQuery('''
      EXPLAIN QUERY PLAN
      SELECT m.*, t.name, t.muted
        FROM messages m LEFT JOIN threads t ON t.id = m.thread_id
       WHERE m.deleted = 0 AND m.blocked = 0
         AND NOT EXISTS (SELECT 1 FROM threads __arch
                          WHERE __arch.id = m.thread_id AND __arch.archived = 1)
       ORDER BY m.received_at DESC, m.id DESC
       LIMIT 60
    ''');
    final String text = _planText(plan);
    expect(text, contains('idx_messages_live_order'),
        reason: 'inbox page must use the ordering index: $text');
    expect(text.contains('TEMP B-TREE'), isFalse,
        reason: 'no full sort before LIMIT: $text');
  });

  test('a v16 database gains the ordering index on upgrade without losing rows', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_db_v17_');
    addTearDown(() => dir.delete(recursive: true));
    final String path = '${dir.path}/up.db';

    final Store old = await Store.open(path: path);
    await old.ingest(
      externalId: 'keep_me',
      sender: 'VM-HDFCBK',
      body: 'Rs 250 debited from A/c XX4321 at SWIGGY. Avl Bal INR 900.',
      receivedAt: DateTime.now().millisecondsSinceEpoch,
      engine: engine,
    );
    // Put the database back into the previous release's shape: no new index and
    // schema version 16.
    await old.db.execute('DROP INDEX idx_messages_live_order');
    await old.db.execute('PRAGMA user_version = 16');
    await old.close();

    final Store upgraded = await Store.open(path: path);
    addTearDown(upgraded.close);
    expect(await upgraded.db.getVersion(), kSchemaVersion);
    expect(await _indexNames(upgraded), contains('idx_messages_live_order'));
    expect(await upgraded.messageCount(), 1, reason: 'upgrade must not touch stored rows');
  });
}
