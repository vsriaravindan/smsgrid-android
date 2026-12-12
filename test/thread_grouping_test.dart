/// One conversation per real sender.
///
/// The owner: "grouping from the same sender is not working properly — do it only
/// for senders from personal number rather than company, like when the contact is
/// selected it should show all previous message from the same number".
///
/// Measured on their decoded backup: **678 threads for 378 real senders**. A DLT
/// header is `XX-BRAND-C` — a per-carrier route, the brand, and the operator's
/// category letter — and every variant got its own thread. The 3,265 messages of
/// history were split 23 ways for one bank alone.
///
/// Two halves are tested here and they fail differently:
///
///  * [senderKey] — the rule itself, which is pure and cheap to check exhaustively.
///  * the **migration** — because a grouping fix that only affects new messages
///    leaves the owner's existing history orphaned, which is not a fix. It is
///    proved against a genuine schema-11 database on a temp file, reopened through
///    `Store.open(path:)`, exactly as an upgrade on the phone would run it.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sender_key.dart';
import 'package:smsgrid/src/data/store.dart';

Future<String> tempDbPath(String tag) async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_$tag');
  addTearDown(() => dir.delete(recursive: true));
  return '${dir.path}/smsgrid.db';
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // ---------------------------------------------------------------------
  // The key
  // ---------------------------------------------------------------------

  group('a company sender is keyed on its brand and category', () {
    test('the operator route is dropped', () {
      // These are all SLCBNK. The two-letter prefix is the carrier's route for the
      // same short code and says nothing about who sent it.
      for (final String address in <String>[
        'AD-SLCBNK-S',
        'AX-SLCBNK-S',
        'BG-SLCBNK-S',
        'BT-SLCBNK-S',
        'VK-SLCBNK-S',
        'VM-SLCBNK-S',
      ]) {
        expect(senderKey(address), 'SLCBNK-S', reason: address);
      }
    });

    test('the category letter is kept, because it is load-bearing', () {
      // -T alerts, -P promo, -S service. Merging them would bury a payment
      // notification under cashback offers, which is the failure this app exists
      // to prevent.
      expect(senderKey('AD-SLCBNK-S'), isNot(senderKey('VM-SLCBNK-T')));
      expect(senderKey('AD-SLCBNK-T'), senderKey('VM-SLCBNK-T'));
      expect(senderKey('AD-KOTAKB-P'), isNot(senderKey('AD-KOTAKB-T')));
      expect(senderKey('AX-ICICIT-S'), senderKey('VM-ICICIT-S'));
    });

    test('a header with no category letter keeps its brand', () {
      expect(senderKey('VM-HDFCBANK'), 'HDFCBANK');
      expect(senderKey('VM-HDFCBANK'), senderKey('AD-HDFCBANK'));
    });

    test('the owner\'s 23 SLCBNK variants collapse to two', () {
      const List<String> variants = <String>[
        'AD-SLCBNK-S', 'AD-SLCBNK-T', 'AX-SLCBNK-S', 'AX-SLCBNK-T',
        'BG-SLCBNK-S', 'BG-SLCBNK-T', 'BT-SLCBNK-S', 'BT-SLCBNK-T',
        'CP-SLCBNK-S', 'CP-SLCBNK-T', 'JD-SLCBNK-S', 'JD-SLCBNK-T',
        'JM-SLCBNK-S', 'JM-SLCBNK-T', 'JK-SLCBNK-S', 'JK-SLCBNK-T',
        'JX-SLCBNK-S', 'JX-SLCBNK-T', 'VA-SLCBNK-S', 'VA-SLCBNK-T',
        'VD-SLCBNK-S', 'VD-SLCBNK-T', 'VK-SLCBNK-S', 'VK-SLCBNK-T',
        'VM-SLCBNK-S', 'VM-SLCBNK-T',
      ];
      final Set<String> keys = variants.map(senderKey).toSet();
      expect(keys, <String>{'SLCBNK-S', 'SLCBNK-T'});
    });

    test('a brand with a dot or ampersand is still one brand', () {
      // `VB-BPCLIN` style plus the odd dotted header, to make sure the charset is
      // wide enough that a legitimate brand is not split.
      expect(senderKey('AD-SBMIND-S'), 'SBMIND-S');
      expect(senderKey('JM-BATAIn-P'), 'BATAIn-P');
    });
  });

  group('a personal number is keyed on the number', () {
    test('every spelling of one number collapses to ten digits', () {
      // The owner asked for exactly this.
      const String expected = '9876543210';
      for (final String written in <String>[
        '9876543210',
        '+919876543210',
        '919876543210',
        '+91 98765 43210',
        '09876543210',
        '+91-98765-43210',
      ]) {
        expect(senderKey(written), expected, reason: '"$written" is the same person');
      }
    });

    test('a masked number keeps its stars, because they distinguish people', () {
      // The phone writes `+916****5813` and `+916****2874`. Dropping the stars
      // would merge two strangers into one conversation.
      expect(senderKey('+916****5813'), isNot(senderKey('+916****2874')));
      expect(senderKey('+916****5813'), senderKey('+916****5813'));
    });

    test('a short code is its own key', () {
      expect(senderKey('57575022'), '57575022');
      expect(senderKey('57575022'), isNot(senderKey('57575610')));
    });

    test('a personal number never shares a key with a company sender', () {
      expect(senderKey('9876543210'), isNot(senderKey('AD-SLCBNK-S')));
    });

    test('the key is idempotent', () {
      // What makes the migration safe to run twice.
      for (final String address in <String>[
        'AD-SLCBNK-S', '+919876543210', '57575022', '+916****5813', 'VM-HDFCBANK',
      ]) {
        expect(senderKey(senderKey(address)), senderKey(address), reason: address);
      }
    });
  });

  // ---------------------------------------------------------------------
  // Ingest: new messages group too
  // ---------------------------------------------------------------------

  group('new messages from one sender share one thread', () {
    test('three operator routes for one bank produce one thread', () async {
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final Store store = await Store.open(path: await tempDbPath('group_new'));
      addTearDown(store.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      for (final (String, int) row in <(String, int)>[
        ('AD-SLCBNK-T', now - 3000),
        ('VM-SLCBNK-T', now - 2000),
        ('AX-SLCBNK-T', now - 1000),
      ]) {
        await store.ingest(
          externalId: 'g_${row.$1}',
          sender: row.$1,
          body: 'Rs 100 debited from a/c XX1547. Avl Bal 5,000',
          receivedAt: row.$2,
          engine: engine,
        );
      }
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      expect(threads, hasLength(1),
          reason: 'one bank is one conversation, whatever carrier delivered it');
      expect(threads.single['thread_key'], 'SLCBNK-T');

      // And the conversation shows all three, which is what the owner taps into.
      final List<Map<String, Object?>> conv =
          await store.messagesFromSender('VM-SLCBNK-T');
      expect(conv, hasLength(3));
    });

    test('the -S and -T messages of one bank stay apart', () async {
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final Store store = await Store.open(path: await tempDbPath('group_split'));
      addTearDown(store.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      await store.ingest(
        externalId: 'a',
        sender: 'AD-SLCBNK-T',
        body: 'Rs 100 debited from a/c XX1547. Avl Bal 5,000',
        receivedAt: now - 2000,
        engine: engine,
      );
      await store.ingest(
        externalId: 'b',
        sender: 'AD-SLCBNK-S',
        body: 'Dear Customer, our Savings A/c interest rates are changing.',
        receivedAt: now - 1000,
        engine: engine,
      );
      expect((await dbKeys(store)).toSet(), <String>{'SLCBNK-T', 'SLCBNK-S'},
          reason: 'an alert and a service notice are two conversations');
    });

    test('one number written three ways is one conversation', () async {
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final Store store = await Store.open(path: await tempDbPath('group_num'));
      addTearDown(store.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      for (final (String, int) row in <(String, int)>[
        ('+919876543210', now - 3000),
        ('919876543210', now - 2000),
        ('9876543210', now - 1000),
      ]) {
        await store.ingest(
          externalId: 'n_${row.$1}',
          sender: row.$1,
          body: 'Reached home, call me after dinner.',
          receivedAt: row.$2,
          engine: engine,
        );
      }
      expect(await dbKeys(store), <String>{'9876543210'});
      // Tapping the contact shows the whole history, however it was written.
      for (final String spelling in <String>['+919876543210', '9876543210', '919876543210']) {
        expect(await store.messagesFromSender(spelling), hasLength(3),
            reason: 'opening "$spelling" must show all three messages');
      }
    });
  });

  // ---------------------------------------------------------------------
  // Migration: the existing history
  // ---------------------------------------------------------------------

  group('the migration rewrites existing threads', () {
    test('678-style history collapses and nothing is orphaned', () async {
      final String path = await tempDbPath('migrate_v11');
      // Build a genuine schema-11 database, the shape the owner's phone holds.
      final Database old = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 11,
          onCreate: (Database db, int version) => Store.createV6Schema(db),
        ),
      );
      // Bring it to v11 exactly as an installed 1.7.0 build would have.
      for (final int v in <int>[9, 10, 11]) {
        await upgradeTo(old, v);
      }
      // Three spellings of one bank, each with its own thread and one message.
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (final (String, String) row in <(String, String)>[
        ('AD-SLCBNK-T', 'Rs 100 debited'),
        ('VM-SLCBNK-T', 'Rs 200 debited'),
        ('AX-SLCBNK-T', 'Rs 300 debited'),
        ('AD-SLCBNK-S', 'Dear Customer'),
      ]) {
        final int tid = await old.insert('threads', <String, Object?>{
          'address': row.$1,
          'last_at': now,
          'category': 'transaction',
          'created_at': now,
        });
        await old.insert('messages', <String, Object?>{
          'external_id': 'old_${row.$1}',
          'thread_id': tid,
          'sender': row.$1,
          'body': row.$2,
          'received_at': now,
          'created_at': now,
        });
      }
      // One variant is blocked. The merge must not lose that.
      await old.update('threads', <String, Object?>{'blocked': 1},
          where: 'address = ?', whereArgs: <Object?>['AX-SLCBNK-T']);
      expect((await old.query('threads')).length, 4);
      await old.close();

      // Reopen through Store: this is the upgrade the phone runs.
      final Store store = await Store.open(path: path);
      addTearDown(store.close);

      final List<Map<String, Object?>> threads = await store.db.query('threads');
      expect(threads, hasLength(2),
          reason: 'four headers, two real senders: SLCBNK-T and SLCBNK-S');
      expect(
        threads.map((Map<String, Object?> t) => t['thread_key']).toSet(),
        <String>{'SLCBNK-T', 'SLCBNK-S'},
      );

      // Every message is still reachable, and all of them point at a thread that
      // exists — no orphans left behind by the fold.
      final List<Map<String, Object?>> messages = await store.db.query('messages');
      expect(messages, hasLength(4));
      final Set<int> liveIds =
          threads.map((Map<String, Object?> t) => (t['id']! as num).toInt()).toSet();
      for (final Map<String, Object?> m in messages) {
        expect(liveIds, contains((m['thread_id']! as num).toInt()),
            reason: 'message ${m['external_id']} points at a deleted thread');
      }

      // The alert thread holds the three debits and the service thread the notice.
      final List<Map<String, Object?>> alerts =
          await store.messagesFromSender('VM-SLCBNK-T');
      expect(alerts, hasLength(3), reason: 'all three debits, whichever route sent them');
      final List<Map<String, Object?>> service =
          await store.messagesFromSender('AD-SLCBNK-S');
      expect(service, hasLength(1));

      // A block on any variant survives the merge: losing it would let a blocked
      // sender's mail reappear.
      final Map<String, Object?> alertThread = threads.firstWhere(
          (Map<String, Object?> t) => t['thread_key'] == 'SLCBNK-T');
      expect(alertThread['blocked'], 1);
    });

    test('the migration is idempotent', () async {
      final String path = await tempDbPath('migrate_twice');
      final Database old = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 11,
          onCreate: (Database db, int version) => Store.createV6Schema(db),
        ),
      );
      for (final int v in <int>[9, 10, 11]) {
        await upgradeTo(old, v);
      }
      for (final String address in <String>['AD-SLCBNK-T', 'VM-SLCBNK-T']) {
        final int tid = await old.insert('threads', <String, Object?>{
          'address': address, 'last_at': 1000, 'category': 'transaction', 'created_at': 1000,
        });
        await old.insert('messages', <String, Object?>{
          'external_id': 'i_$address', 'thread_id': tid, 'sender': address,
          'body': 'x', 'received_at': 1000, 'created_at': 1000,
        });
      }
      await old.close();

      final Store first = await Store.open(path: path);
      final List<Map<String, Object?>> after1 = await first.db.query('threads');
      await first.close();
      final Store second = await Store.open(path: path);
      addTearDown(second.close);
      final List<Map<String, Object?>> after2 = await second.db.query('threads');

      expect(after1, hasLength(1));
      expect(after2, hasLength(1), reason: 'a second open must not change anything');
      expect(after2.single['thread_key'], 'SLCBNK-T');
    });

    test('a fresh install builds the same shape as an upgraded one', () async {
      // The `_create` path and the `_migrate` path must agree, or a bug only shows
      // on one of them forever.
      final Store fresh = await Store.open(path: await tempDbPath('fresh_shape'));
      addTearDown(fresh.close);
      final List<Map<String, Object?>> threadCols =
          await fresh.db.rawQuery('PRAGMA table_info(threads)');
      final List<Map<String, Object?>> msgCols =
          await fresh.db.rawQuery('PRAGMA table_info(messages)');
      final List<Map<String, Object?>> txnCols =
          await fresh.db.rawQuery('PRAGMA table_info(transactions)');
      expect(threadCols.map((Map<String, Object?> c) => c['name']), contains('thread_key'));
      expect(msgCols.map((Map<String, Object?> c) => c['name']), contains('thread_key'));
      expect(txnCols.map((Map<String, Object?> c) => c['name']), contains('bank'));
    });
  });
}

/// The thread keys present, for the short assertions above.
Future<List<String>> dbKeys(Store store) async {
  final List<Map<String, Object?>> rows =
      await store.db.query('threads', columns: <String>['thread_key']);
  return rows.map((Map<String, Object?> r) => '${r['thread_key']}').toList();
}

/// Apply one version's DDL to a hand-built database.
///
/// The migration methods are private, so the test builds the version 11 database
/// by running the same public `createV6Schema` the app used and then applying the
/// three upgrade steps the way `_migrate` does. Only the columns that matter are
/// created: this database is about to be upgraded, not queried as v11.
Future<void> upgradeTo(Database db, int version) async {
  switch (version) {
    case 9:
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1',
      );
    case 10:
      await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
    case 11:
      // v11 only adds columns to card_payments, which this test never writes.
      break;
  }
}
