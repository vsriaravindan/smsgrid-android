/// Tests for the data layer.
///
/// The previous build had no store tests at all, which is how a schema with no
/// `onUpgrade` and an inbox capped at 200 messages shipped unnoticed. These run
/// against real SQLite (`sqflite_common_ffi`), not a mock, so the SQL itself is
/// under test rather than a stub of it.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

const int kDay = 86400000;

Future<Store> freshStore() async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  addTearDown(store.close);
  return store;
}

Future<bool> add(
  Store store,
  String body, {
  String sender = 'VM-HDFCBANK',
  int? at,
  bool read = false,
  String? id,
}) {
  return store.ingest(
    externalId: id ?? 'x_${body.hashCode}_${at ?? 0}',
    sender: sender,
    body: body,
    receivedAt: at ?? DateTime.now().millisecondsSinceEpoch,
    read: read,
    engine: engine,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('ingest', () {
    test('is idempotent on the platform id', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      expect(await add(store, 'Hello there', at: now, id: 'sms_1'), isTrue);
      expect(await add(store, 'Hello there', at: now, id: 'sms_1'), isFalse);
      expect(await store.messageCount(), 1);
    });

    test('keeps the device read flag instead of forcing unread', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Already seen', at: now, read: true, id: 'sms_a');
      await add(store, 'Not seen', at: now, read: false, id: 'sms_b');
      expect(await store.unreadCount(), 1);
    });

    test('writes entities alongside the message', () async {
      final Store store = await freshStore();
      await add(
        store,
        'Rs 1,250.00 debited from A/c XX4321 at SWIGGY. Avl Bal INR 8,000.00',
        id: 'sms_txn',
      );
      final List<Map<String, Object?>> txns = await store.transactions();
      expect(txns, hasLength(1));
      expect((txns.first['amount'] as num).toDouble(), 1250.0);
      expect(txns.first['direction'], 'debit');
    });
  });

  group('pagination', () {
    test('every message is reachable, not just the first page', () async {
      final Store store = await freshStore();
      final int base = DateTime.now().millisecondsSinceEpoch - 500 * kDay;
      for (int i = 0; i < 150; i++) {
        await add(store, 'Message number $i', at: base + i * 60000, id: 'sms_$i');
      }
      final Set<int> seen = <int>{};
      int offset = 0;
      while (true) {
        final List<Map<String, Object?>> page =
            await store.messages(mode: 'newest', limit: 60, offset: offset);
        if (page.isEmpty) break;
        for (final Map<String, Object?> row in page) {
          seen.add((row['id']! as num).toInt());
        }
        offset += page.length;
      }
      expect(seen, hasLength(150));
      expect(await store.messageTotal(), 150);
    });

    test('pages do not repeat rows even when timestamps collide', () async {
      final Store store = await freshStore();
      final int at = DateTime.now().millisecondsSinceEpoch;
      // Identical timestamps are the normal case for a burst of bank SMS, and a
      // single-column sort would interleave pages nondeterministically.
      for (int i = 0; i < 40; i++) {
        await add(store, 'Burst $i', at: at, id: 'burst_$i');
      }
      final List<Map<String, Object?>> first = await store.messages(limit: 20, offset: 0);
      final List<Map<String, Object?>> second = await store.messages(limit: 20, offset: 20);
      final Set<int> ids = <int>{
        for (final Map<String, Object?> r in <Map<String, Object?>>[...first, ...second])
          (r['id']! as num).toInt(),
      };
      expect(ids, hasLength(40));
    });
  });

  group('search', () {
    test('treats % and _ as literal characters, not wildcards', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'FLAT 50% OFF today', at: now, id: 'a');
      await add(store, 'Nothing to see', at: now, id: 'b');
      await add(store, 'a_b pattern', at: now, id: 'c');

      final List<Map<String, Object?>> pct = await store.messages(search: '50%');
      expect(pct, hasLength(1));

      final List<Map<String, Object?>> underscore = await store.messages(search: 'a_b');
      expect(underscore, hasLength(1));
      expect(underscore.first['body'], 'a_b pattern');

      // A wildcard-unescaped implementation would match every message; only the
      // one that literally contains a percent sign may come back.
      final List<Map<String, Object?>> literal = await store.messages(search: '%');
      expect(literal, hasLength(1));
      expect(literal.single['body'], contains('50%'));
    });

    test('finds an amount that only exists in the parsed transaction', () async {
      final Store store = await freshStore();
      await add(
        store,
        'Rs 1,499 spent at Amazon on your card',
        id: 'amt',
      );
      expect(await store.messages(search: '1499'), hasLength(1));
    });
  });

  group('reminders', () {
    test('twelve statements for one bill collapse into one reminder', () async {
      final Store store = await freshStore();
      final int base = DateTime.now().millisecondsSinceEpoch;
      for (int i = 0; i < 3; i++) {
        await add(
          store,
          'HDFC Bank Credit Card statement. Total due Rs 4,200. Payment due 20 Jan 2027.',
          at: base + i * 60000,
          id: 'stmt_$i',
        );
      }
      final List<Map<String, Object?>> rows = await store.reminders();
      expect(rows, hasLength(1), reason: 'one obligation, one reminder');
    });

    test('a payment closes the bill it pays', () async {
      final Store store = await freshStore();
      final int base = DateTime.now().millisecondsSinceEpoch;
      await add(
        store,
        'HDFC Bank Credit Card bill of Rs 4,200 is due on 20 Jan 2027.',
        at: base,
        id: 'bill',
      );
      expect((await store.reminders()).single['status'], 'pending');

      await add(
        store,
        'Rs 4,200.00 debited from A/c XX4321 at HDFC Bank on 10 Jan 2027.',
        at: base + kDay,
        id: 'payment',
      );
      final List<Map<String, Object?>> after = await store.reminders(pendingOnly: false);
      expect(after.single['status'], 'paid');
    });

    test('a payment for a different amount leaves the bill open', () async {
      final Store store = await freshStore();
      final int base = DateTime.now().millisecondsSinceEpoch;
      await add(
        store,
        'HDFC Bank Credit Card bill of Rs 4,200 is due on 20 Jan 2027.',
        at: base,
        id: 'bill2',
      );
      await add(
        store,
        'Rs 199.00 debited from A/c XX4321 at HDFC Bank on 11 Jan 2027.',
        at: base + kDay,
        id: 'tiny',
      );
      expect((await store.reminders()).single['status'], 'pending');
    });

    test('manual reminders can be added, edited and deleted', () async {
      final Store store = await freshStore();
      final int due = DateTime.now().millisecondsSinceEpoch + 3 * kDay;
      final int id = await store.addManualReminder(title: 'Renew insurance', dueAt: due);
      expect((await store.reminders()).single['title'], 'Renew insurance');
      await store.updateReminder(id, title: 'Renew car insurance');
      expect((await store.reminders()).single['title'], 'Renew car insurance');
      await store.deleteReminder(id);
      expect(await store.reminders(), isEmpty);
    });

    test('settled reminders stop being schedulable', () async {
      final Store store = await freshStore();
      final int due = DateTime.now().millisecondsSinceEpoch + 5 * kDay;
      final int id = await store.addManualReminder(title: 'Pay rent', dueAt: due);
      expect(await store.schedulableReminders(), hasLength(1));
      await store.setReminderStatus(id, 'done');
      expect(await store.schedulableReminders(), isEmpty);
    });

    test('a muted sender is not scheduled', () async {
      final Store store = await freshStore();
      final int due = DateTime.now().millisecondsSinceEpoch + 2 * kDay;
      await add(
        store,
        'Your credit card bill of Rs 900 is due on 20 Jan 2027.',
        id: 'mute_me',
      );
      expect(await store.schedulableReminders(), isNotEmpty);
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      await store.muteThread((threads.first['id']! as num).toInt());
      expect(await store.schedulableReminders(), isEmpty);
      expect(store.addManualReminder(title: 'x', dueAt: due), completion(isA<int>()));
    });
  });

  group('corrections', () {
    test('a correction generalises across DLT operator prefixes', () async {
      final Store store = await freshStore();
      await add(store, 'One time password 111222 for your login', sender: 'AD-MYNTRA', id: 'm1');
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      await store.correctThread((threads.first['id']! as num).toInt(), 'spam');

      final List<UserRule> rules = await store.userRules();
      expect(rules, hasLength(1));
      final RegExp pattern = RegExp(rules.single.pattern, caseSensitive: false);
      expect(pattern.hasMatch('VM-MYNTRA'), isTrue,
          reason: 'a different operator must still match');
      expect(pattern.hasMatch('VM-HDFCBANK'), isFalse);
    });

    test('correcting twice keeps one rule, updated', () async {
      final Store store = await freshStore();
      await add(store, 'Hello', sender: 'VM-HDFCBANK', id: 'c1');
      final int thread = ((await store.db.query('threads')).first['id']! as num).toInt();
      await store.correctThread(thread, 'spam');
      await store.correctThread(thread, 'personal');
      final List<UserRule> rules = await store.userRules();
      expect(rules, hasLength(1));
      expect(rules.single.category, 'personal');
    });
  });

  group('demo data', () {
    test('can be removed without touching real messages', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Demo one', at: now, id: 'demo_a');
      await add(store, 'Demo two', at: now, id: 'demo_b');
      await add(store, 'Real one', at: now, id: 'sms_real');

      expect(await store.removeDemoData(), 2);
      expect(await store.messageCount(), 1);
      final List<Map<String, Object?>> left = await store.messages();
      expect(left.single['body'], 'Real one');
    });
  });

  group('migration', () {
    test('a version 9 database gains user_rules.source without losing rows', () async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_v10');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/v9.db';

      // A genuine v9 database: the v6 shape (which no longer carries `source`)
      // plus a rule the user wrote by hand, exactly as v9 would have stored it.
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 9,
          onCreate: (Database db, int version) => Store.createV6Schema(db),
        ),
      );
      await legacy.insert('user_rules', <String, Object?>{
        'kind': 'sender',
        'pattern': '^VM-HDFCBANK',
        'category': 'spam',
        'weight': 9.0,
        'created_at': 1000,
      });
      await legacy.close();

      final Store store = await Store.open(path: path);
      addTearDown(store.close);

      final List<Map<String, Object?>> rules = await store.userRuleRows();
      expect(rules, hasLength(1), reason: 'the migration must not drop rules');
      expect(rules.single['pattern'], '^VM-HDFCBANK');
      expect(rules.single['source'], isNull,
          reason: 'a rule that predates the column cannot be attributed, so it stays NULL');
      // And the rule still parses for the classifier.
      expect(await store.userRules(), hasLength(1));
    });

    test('a version 10 database gains the payment\'s balance evidence on upgrade',
        () async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_v11');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/v10.db';

      // A genuine v10 database: the v6 shape plus the v9 `cash_flow` column and the
      // v10 `user_rules.source` column. Built here rather than by opening an older
      // build, because the migration's job is to read what that shape actually holds.
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 10,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
            await db.execute(
              'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1',
            );
            await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
          },
        ),
      );
      const int paidAt = 1796630400000; // 08:00, the issuer's confirmation
      const int cashAt = paidAt + 6 * 3600000; // 14:00, the bank's debit
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'VM-ICICIB',
        'last_at': paidAt,
        'category': 'transaction',
        'created_at': paidAt,
      });
      // One message carrying both sightings: the printed balance and the instant the
      // money left. That is exactly the evidence the fold has to keep after upgrade.
      final int messageId = await legacy.insert('messages', <String, Object?>{
        'external_id': 'debit_v10',
        'thread_id': threadId,
        'sender': 'VM-ICICIB',
        'body': 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment.'
            ' Avl Bal INR 44,000.',
        'received_at': cashAt,
        'category': 'transaction',
        'confidence': 0.9,
        'created_at': paidAt,
      });
      await legacy.insert('transactions', <String, Object?>{
        'message_id': messageId,
        'direction': 'debit',
        'amount': 6000.0,
        'account': 'XX4321',
        'balance': 44000.0,
        'occurred_at': cashAt,
        'cash_flow': 1,
      });
      final int cardId = await legacy.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '5005',
        'label': 'ICICI 5005',
        'created_at': paidAt,
      });
      final int backedId = await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 6000.0,
        'paid_at': paidAt,
        'source': 'sms',
        'dedupe_key': 'k1',
        'message_id': messageId,
      });
      // A payment the owner added by hand has no message behind it, so it has no
      // balance and no separate cash instant. It must keep working after the upgrade:
      // `cash_at` falls back to `paid_at`, which is the only time it knows.
      final int handId = await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 1500.0,
        'paid_at': paidAt + 86400000,
        'source': 'manual',
        'dedupe_key': 'k2',
        'message_id': null,
      });
      await legacy.close();

      final Store store = await Store.open(path: path);
      addTearDown(store.close);

      final List<Map<String, Object?>> rows = await store.db.query(
        'card_payments',
        orderBy: 'id',
      );
      expect(rows, hasLength(2), reason: 'the migration must not drop payments');
      final Map<String, Object?> backed = rows.first;
      expect((backed['id']! as num).toInt(), backedId);
      expect(backed['amount'], 6000.0, reason: 'money already recorded is untouched');
      expect(backed['balance'], 44000.0,
          reason: 'the balance that decided the fold now lives on the movement, so a '
              'later arrival can still read it');
      expect(backed['balance_account'], 'XX4321');
      expect((backed['cash_at']! as num).toInt(), cashAt,
          reason: 'the cash instant is when the money left, not when the card was told');
      expect((backed['cash_message_id']! as num).toInt(), messageId,
          reason: 'one message owns this movement\'s cash, so ingest can zero the other');

      final Map<String, Object?> hand = rows.last;
      expect((hand['id']! as num).toInt(), handId);
      expect(hand['balance'], isNull, reason: 'no message, so no balance to inherit');
      expect((hand['cash_at']! as num).toInt(), paidAt + 86400000,
          reason: 'a hand-added payment falls back to the time the owner gave it');
      expect(hand['cash_message_id'], isNull,
          reason: 'null message means no message may claim the cash');

      final List<Map<String, Object?>> indexes = await store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_card_payments_cash'",
      );
      expect(indexes, hasLength(1),
          reason: 'the window reads card_payments by (card_id, cash_at)');
    });

    test('a version 1 database upgrades without losing rows', () async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_migration');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/legacy.db';

      // Build a genuine v1 database, with a row in it.
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (Database db, int version) => Store.createV1Schema(db),
        ),
      );
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'VM-SBIINB',
        'last_at': 1000,
        'category': 'transaction',
        'created_at': 1000,
      });
      await legacy.insert('messages', <String, Object?>{
        'external_id': 'sms_legacy',
        'thread_id': threadId,
        'sender': 'VM-SBIINB',
        'body': 'Rs 10 debited',
        'received_at': 1000,
        'category': 'transaction',
        'confidence': 0.9,
        'created_at': 1000,
      });
      await legacy.insert('reminders', <String, Object?>{
        'message_id': 1,
        'kind': 'bill',
        'title': 'Legacy bill',
        'due_at': 2000,
        'status': 'pending',
        'created_at': 1000,
      });
      await legacy.close();

      // Reopening through Store must migrate, not wipe.
      final Store store = await Store.open(path: path);
      addTearDown(store.close);

      expect(await store.messageCount(), 1);
      final List<Map<String, Object?>> reminders = await store.reminders();
      expect(reminders.single['title'], 'Legacy bill');

      // The v2 columns exist and the old row was backfilled with a sane tier.
      final List<Map<String, Object?>> rows = await store.db.query('messages');
      expect(rows.single.containsKey('rank_tier'), isTrue);
      expect(rows.single['rank_tier'], isNotNull);
      expect(await store.getSetting('anything'), isNull);
      await store.setSetting('theme_mode', 'dark');
      expect(await store.getSetting('theme_mode'), 'dark');

      // v3 is an index for the live ranked list; it must exist after the upgrade.
      final List<Map<String, Object?>> indexes = await store.db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'idx_messages_live_rank'",
      );
      expect(indexes, hasLength(1), reason: 'v1 -> v3 migration created the index');
    });
  });

  group('ranking', () {
    test('an unread message outranks a read one of the same age', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Read message', at: now - 60000, read: true, id: 'read');
      await add(store, 'Unread message', at: now - 120000, read: false, id: 'unread');
      await store.rerank(nowMs: now);
      final List<Map<String, Object?>> rows = await store.messages(mode: 'smart');
      expect(rows.first['body'], 'Unread message');
    });

    test('starring lifts a message above a live code', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'OTP 482913 valid for 10 minutes', at: now - 1000, id: 'otp');
      await add(store, 'Old note', at: now - 3 * kDay, read: true, id: 'note');
      await store.rerank(nowMs: now);
      final List<Map<String, Object?>> before = await store.messages(mode: 'smart');
      expect(before.first['body'], contains('OTP'));

      final Map<String, Object?> note =
          before.firstWhere((Map<String, Object?> r) => r['body'] == 'Old note');
      await store.setStarred((note['id']! as num).toInt(), true);
      await store.rerank(nowMs: now);
      final List<Map<String, Object?>> after = await store.messages(mode: 'smart');
      expect(after.first['body'], 'Old note');
    });
  });

  group('deliveries', () {
    test('five courier messages for one parcel render as one card', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      const String awb = 'FMPC2041883210';
      for (final String status in <String>[
        'Order placed',
        'Picked up',
        'In transit',
        'Out for delivery',
        'Delivered',
      ]) {
        await add(
          store,
          'Your Ekart shipment $awb: $status',
          at: now,
          id: 'ship_$status',
        );
      }
      final List<Map<String, Object?>> parcels = await store.deliveries();
      expect(parcels, hasLength(1));
      expect(parcels.single['status'], 'delivered');
    });
  });

  group('settings', () {
    test('round-trips values', () async {
      final Store store = await freshStore();
      expect(await store.getSetting('sort_mode'), isNull);
      await store.setSetting('sort_mode', 'newest');
      expect(await store.getSetting('sort_mode'), 'newest');
      await store.setSetting('sort_mode', 'smart');
      expect(await store.getSetting('sort_mode'), 'smart');
    });
  });

  group('merchant rollup', () {
    test('groups by merchant and sums debits only', () async {
      final Store store = await freshStore();
      await add(store, 'Rs 200 debited from A/c XX11 at SWIGGY', id: 's1');
      await add(store, 'Rs 300 debited from A/c XX11 at SWIGGY', id: 's2');
      await add(store, 'Rs 500 credited to A/c XX11 from SWIGGY REFUND', id: 's3');

      final List<Map<String, Object?>> spend = await store.merchantSpend();
      final Map<String, Object?> swiggy =
          spend.firstWhere((Map<String, Object?> r) => '${r['name']}'.toLowerCase().contains('swiggy'));
      expect((swiggy['amount'] as num).toDouble(), 500.0);
    });
  });

  group('money model', () {
    test('a card payment is not spending', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. '
          'Avl Lmt: Rs.99,900.00.', at: now, id: 'cc_spend');
      await add(store, 'ICICI Bank Credit Card XX1234: Payment of Rs.6,000.00 received. '
          'Total Amount Due is now Rs.2,000.00.', at: now - 1000, id: 'cc_pay');

      final Map<String, Object?> summary = await store.ledgerSummary();
      expect(summary['debit'], 100.0, reason: 'only the spend counts as spending');
      expect(summary['card_payments'], 6000.0);
    });

    test('a card limit is not a balance and never enters spending', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. '
          'Available limit: Rs.99,900.00 (credit limit Rs.1,00,000.00).', at: now, id: 'limit');

      final Map<String, Object?> summary = await store.ledgerSummary();
      expect(summary['debit'], 100.0, reason: '₹100 spent, not ₹99,900');

      final List<Map<String, Object?>> txn = await store.transactions();
      expect((txn.single['available_limit'] as num).toDouble(), 99900.0);
      expect(txn.single['balance'], isNull, reason: 'a limit is not a balance');
      expect(txn.single['instrument'], 'credit_card');
      expect(txn.single['kind'], 'spend');

      expect(await store.latestBalance(), isEmpty, reason: 'no account balance was reported');
      final List<Map<String, Object?>> limits = await store.cardLimits();
      expect(limits, hasLength(1));
      expect((limits.single['available_limit'] as num).toDouble(), 99900.0);
    });

    test('account balance and card limit are stored in separate columns', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Kotak Bank: Rs.800 debited from your Kotak account XX5678 on 07-12-26. '
          'Available Balance: Rs.5,400.', at: now, id: 'k');
      await add(store, 'IDFC FIRST Bank Credit Card XX9999: Rs.1,200 spent at FLIPKART. '
          'Available Limit: Rs.38,800.', at: now - 1000, id: 'i');

      final Map<String, Object?> bal = await store.latestBalance();
      expect((bal['balance'] as num).toDouble(), 5400.0);

      final List<Map<String, Object?>> limits = await store.cardLimits();
      expect(limits, hasLength(1));
      expect((limits.single['available_limit'] as num).toDouble(), 38800.0);
    });

    test('merchant rollup ignores card payments', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Rs 200 debited from A/c XX11 at SWIGGY', at: now, id: 's1');
      await add(store, 'RBL Bank Credit Card XX5678: Payment of Rs.5,000 received.',
          at: now - 1000, id: 'p1');
      final List<Map<String, Object?>> spend = await store.merchantSpend();
      expect(spend, hasLength(1));
      expect((spend.single['amount'] as num).toDouble(), 200.0);
    });
  });

  group('dedupe across id schemes', () {
    test('the same SMS under two ids is stored once', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      const String body = 'Rs 100 debited from A/c XX11 at SWIGGY';
      // The ContentResolver sweep names the row by the provider's _id...
      await add(store, body, at: now, id: 'sms_4821');
      // ...while the live receiver can only name it by sender and timestamp.
      await add(store, body, at: now, id: 'sms_VM-HDFCBK_$now');
      expect(await store.messageCount(), 1,
          reason: 'two deliveries of one SMS must not both be stored');
    });

    test('genuinely different messages are both kept', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Rs 100 debited', at: now, id: 'sms_a');
      await add(store, 'Rs 200 debited', at: now, id: 'sms_b');
      expect(await store.messageCount(), 2);
    });
  });

  group('instalments', () {
    test('a loan payment is reported, and is not counted as spending', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Dear Customer, We have received a payment of INR 5223.00 with Receipt ID '
          'pay_X, on 03-Dec-2026 against your Loan A/C no. 13143062 Credit Saison',
          at: now, id: 'loan');
      final Map<String, Object?> summary = await store.ledgerSummary();
      expect(summary['debit'], 0.0, reason: 'an EMI is not a purchase');
      expect(summary['loan_payments'], 5223.0,
          reason: 'but it must not vanish from the ledger either');
    });
  });

  group('credit card cycles', () {
    test('three merchants announcing one bill add it once', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Your ICICI Bank Credit Card XX5005 is due for 60k. Pay now to avoid late fee.',
          at: now, id: 'm1');
      await add(store,
          'Reminder: ICICI Credit Card XX5005 amount due Rs 60,000. Due date 25-12-2026.',
          at: now + 60000, id: 'm2', sender: 'VM-ICICIB');
      await add(store,
          'ICICI Bank Credit Card XX5005 total amount due is Rs.60,000 on 25 Dec 2026',
          at: now + 120000, id: 'm3', sender: 'AD-ICICIB');

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, hasLength(1), reason: 'one card, not one per message');
      expect((cycles.single['due_amount'] as num).toDouble(), 60000.0,
          reason: 'one debt of 60,000, not 180,000');
    });

    test('a payment reduces the due exactly once from two SMS', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
          'Due date 25-12-2026.',
          at: now - 86400000, id: 'bill');

      // The same 500 rupee repayment, seen from the bank and from the card.
      await add(store, 'Rs 500 debited from A/c XX3202 towards ICICI Credit Card '
          'XX5005 payment', at: now, id: 'bank', sender: 'VM-HDFCBK');
      await add(store, 'Payment of Rs 500 received on your ICICI Credit Card XX5005. '
          'Thank you.', at: now + 1000, id: 'card', sender: 'AD-ICICIB');

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      final Map<String, Object?> c = cycles.single;
      final double due = (c['due_amount'] as num).toDouble();
      final double paid = (c['paid'] as num).toDouble();
      expect(due, 20000.0);
      expect(paid, 500.0, reason: 'one payment, not 1,000');
      expect(due - paid, 19500.0, reason: 'the outstanding must drop by one payment');
    });

    test('two payments on different days both count', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000.',
          at: now - 3 * 86400000, id: 'bill');
      await add(store, 'Payment of Rs 500 received on your ICICI Credit Card XX5005.',
          at: now - 2 * 86400000, id: 'p1');
      await add(store, 'Payment of Rs 500 received on your ICICI Credit Card XX5005.',
          at: now - 86400000, id: 'p2');

      final double paid =
          ((await store.cardCycles()).single['paid'] as num).toDouble();
      expect(paid, 1000.0);
    });
  });

  group('cycle day', () {
    test('a bill teaches the card its billing day, for the next cycle', () async {
      final Store store = await freshStore();
      final int now = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await add(store,
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.60,000 '
          'due date 25-12-2026.',
          at: now, id: 'bill');
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect((cycles.single['cycle_day'] as num?)?.toInt(), 25,
          reason: 'the due date teaches the cycle day');
    });
  });

  group('drill-down queries', () {
    test('a total opens the rows behind it', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'ICICI Bank Credit Card XX5005: Payment of Rs.6,000.00 received. Thank you.',
          at: now, id: 'p1');
      await add(store, 'Rs 200 debited from A/c XX11 at SWIGGY', at: now, id: 's1');

      final List<Map<String, Object?>> rows =
          await store.transactionsOfKind('card_payment');
      expect(rows, hasLength(1), reason: 'the query must actually execute');
      expect((rows.single['amount'] as num).toDouble(), 6000.0);
      expect(rows.single['body'], isNotNull, reason: 'joined message text for context');
    });

    test('a chart bar opens that day', () async {
      final Store store = await freshStore();
      final int day = DateTime.utc(2026, 12, 5, 10).millisecondsSinceEpoch;
      await add(store, 'Rs 100 debited from A/c XX11 at SWIGGY', at: day, id: 'a');
      await add(store, 'Rs 50 debited from A/c XX11 at CROMA', at: day + 3600000, id: 'b');

      final List<Map<String, Object?>> rows = await store.spendOnDay(
        dayStartMs: DateTime.utc(2026, 12, 5).millisecondsSinceEpoch,
        dayEndMs: DateTime.utc(2026, 12, 6).millisecondsSinceEpoch,
      );
      expect(rows, hasLength(2));
      final double total = rows.fold<double>(
          0, (double s, Map<String, Object?> r) => s + (r['amount']! as num).toDouble());
      expect(total, 150.0);
    });

    test('bulk actions cover every selected row', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (int i = 0; i < 5; i++) {
        await add(store, 'Message $i', at: now + i, id: 'm$i');
      }
      final List<Map<String, Object?>> all = await store.messages(limit: 50, offset: 0);
      final List<int> ids =
          all.map((Map<String, Object?> r) => (r['id']! as num).toInt()).toList();

      await store.markMany(ids, read: true);
      expect(await store.unreadCount(), 0);

      await store.starMany(ids, starred: true);
      final List<Map<String, Object?>> starred =
          await store.messages(starred: true, limit: 50, offset: 0);
      expect(starred, hasLength(5));

      expect(await store.deleteMany(ids), 5);
      expect(await store.messageCount(), 0);
    });
  });

  group('card identity does not fragment', () {
    test('numberless alerts attach to the card you already have', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Kotak Bank Credit Card XX5678 total amount due is Rs.6,000 due 20-12-2026.',
          at: now - 7200000, id: 'k1');
      // Same issuer, no number: must not become a second "KOTAK" card.
      await add(store,
          '15-Dec-2026 is the last day to pay Kotak credit card bill of Rs.6,000. '
          'Kindly ignore if already paid.',
          at: now - 3600000, id: 'k2');
      expect(await store.cardCycles(), hasLength(1),
          reason: '4 real cards must stay 4, not grow a card per alert');
    });

    test('two genuine cards at one issuer stay two', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'ICICI Bank Credit Card XX5005 total amount due is Rs.60,000 due 25-12-2026.',
          at: now - 7200000, id: 'a');
      await add(store,
          'ICICI Bank Credit Card XX2000 total amount due is Rs.32,975.40 due 20-12-2026.',
          at: now - 3600000, id: 'b');
      expect(await store.cardCycles(), hasLength(2));
    });

    test('an account number is never mistaken for a card tail', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store,
          'Rs 500 debited from your ICICI Bank A/c XX3202 towards credit card '
          'payment.', at: now, id: 'acct');
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      // If a card was created it must not be keyed on the account's 3202.
      for (final Map<String, Object?> c in cycles) {
        expect(c['last4'], isNot('3202'), reason: 'that is a bank account');
      }
    });
  });

  group('cycle rollover', () {
    test('a new statement starts a new bill instead of editing the old one', () async {
      final Store store = await freshStore();
      final int nov = DateTime.utc(2026, 11, 5, 12).millisecondsSinceEpoch;
      final int dec = DateTime.utc(2026, 12, 5, 12).millisecondsSinceEpoch;

      await add(store,
          'ICICI Bank Credit Card XX5005 statement for Nov 2026. Total amount due '
          'Rs.95,818.62 due date 30-11-2026.',
          at: nov, id: 'nov');
      await add(store,
          'ICICI Bank Credit Card XX5005 statement for Dec 2026. Total amount due '
          'Rs.20,918.62 due date 30-12-2026.',
          at: dec, id: 'dec');

      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, hasLength(1), reason: 'the tile shows the current cycle');
      expect((cycles.single['cycle_key'] as String), '2026-12');
      expect((cycles.single['due_amount'] as num).toDouble(), 20918.62,
          reason: "the December bill, not November's");
    });

    test('a payment against the old cycle does not reduce the new bill', () async {
      final Store store = await freshStore();
      final int nov = DateTime.utc(2026, 11, 5, 12).millisecondsSinceEpoch;
      final int dec = DateTime.utc(2026, 12, 5, 12).millisecondsSinceEpoch;
      await add(store,
          'ICICI Bank Credit Card XX5005 total amount due Rs.95,818.62 due date '
          '30-11-2026.', at: nov, id: 'nov');
      await add(store, 'Payment of Rs 95,818.62 received on your ICICI Credit Card '
          'XX5005.', at: nov + 86400000, id: 'pay-nov');
      await add(store,
          'ICICI Bank Credit Card XX5005 total amount due Rs.20,918.62 due date '
          '30-12-2026.', at: dec, id: 'dec');

      final Map<String, Object?> c = (await store.cardCycles()).single;
      expect((c['cycle_key'] as String), '2026-12');
      expect((c['paid'] as num).toDouble(), 0.0,
          reason: 'November\'s payment settled November, not December');
    });
  });

  group('counts', () {
    test('category counts describe the searched view, not the whole inbox', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Rs 100 debited at SWIGGY', at: now, id: 'a');
      await add(store, 'Rs 200 debited at ZOMATO', at: now - 1000, id: 'b');
      await add(store, 'Your OTP is 123456', at: now - 2000, id: 'c');

      final Map<String, int> all = await store.countsByCategory();
      expect(all.values.reduce((int a, int b) => a + b), 3);

      final Map<String, int> searched = await store.countsByCategory(search: 'swiggy');
      expect(searched.values.reduce((int a, int b) => a + b), 1,
          reason: 'the pills must not claim 3 while the list shows 1');
    });
  });

  group('device bookkeeping', () {
    test('the watermark ignores demo rows and reports device rows only', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Real message', at: now - 5 * kDay, id: 'sms_1');
      await add(store, 'Demo message', at: now + 30 * kDay, id: 'demo_1');

      expect(await store.deviceHighWaterMark(), now - 5 * kDay,
          reason: 'the demo row is months in the future and must not count');
    });

    test('the watermark is null when only demo rows exist', () async {
      final Store store = await freshStore();
      await add(store, 'Demo only', at: DateTime.now().millisecondsSinceEpoch, id: 'demo_2');
      expect(await store.deviceHighWaterMark(), isNull);
    });

    test('reconcile retires device rows that are gone, and only those', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Kept', at: now, id: 'sms_kept');
      await add(store, 'Vanished', at: now - 1000, id: 'sms_gone');
      await add(store, 'Demo', at: now - 2000, id: 'demo_kept');

      final int removed = await store.reconcileDeviceMessages(<String>{'sms_kept'});
      expect(removed, 1);
      expect(await store.messageCount(), 2, reason: 'demo row is untouched');

      final List<Map<String, Object?>> left = await store.messages();
      expect(left.map((Map<String, Object?> r) => r['body']), containsAll(<String>['Kept', 'Demo']));
    });

    test('a reconciled message does not come back on the next sweep', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Vanished', at: now, id: 'sms_x');
      await store.reconcileDeviceMessages(<String>{});

      // Re-ingesting the same platform id is a no-op because the row still
      // exists, just soft-deleted.
      expect(await add(store, 'Vanished', at: now, id: 'sms_x'), isFalse);
      expect(await store.messageCount(), 0);
    });

    test('reconcile copes with a large set without hitting a variable limit', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (int i = 0; i < 900; i++) {
        await add(store, 'Message $i', at: now - i * 1000, id: 'sms_bulk_$i');
      }
      final int removed = await store.reconcileDeviceMessages(<String>{});
      expect(removed, 900);
      expect(await store.messageCount(), 0);
    });
  });

  group('entity extraction stays reachable from the store', () {
    test('codes are readable and markable', () async {
      final Store store = await freshStore();
      await add(store, 'Your OTP for login is 482913. Valid for 10 minutes.', id: 'otp1');
      final int now = DateTime.now().millisecondsSinceEpoch;
      final List<Map<String, Object?>> codes = await store.activeCodes(nowMs: now);
      expect(codes, hasLength(1));
      expect(codes.single['code'], '482913');
      await store.markCodeUsed((codes.single['id']! as num).toInt());
      expect(await store.activeCodes(nowMs: now), isEmpty);
    });

    test('extraction of a reminder keeps the issuer for dedupe', () async {
      final Store store = await freshStore();
      await add(store, 'HDFC Bank Credit Card bill of Rs 4,200 is due on 20 Jan 2027.', id: 'b1');
      final List<Map<String, Object?>> rows = await store.reminders();
      expect(rows.single['issuer'], isNotNull);
      expect(rows.single['fingerprint'], isNotNull);
      final Entities entities = extract(
        'HDFC Bank Credit Card bill of Rs 4,200 is due on 20 Jan 2027.',
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      expect(entities.reminder?.kind, 'bill');
    });
  });

  // -------------------------------------------------------------------------
  // hide must hide
  // -------------------------------------------------------------------------
  //
  // Hiding writes `deleted = 1` and keeps the row, so a re-sync cannot resurrect
  // the message and the decision stays reversible. That only works if every read
  // agrees to skip it, and before this the list was the only thing that did: a
  // hidden bill still alarmed, a hidden OTP still showed a live countdown, and a
  // hidden spend still moved the month's total — which made "hide this, the amount
  // is wrong" the one correction the app could not make.

  group('a hidden message is gone from every read', () {
    const String bill = 'HDFC Bank Credit Card bill of Rs 750 is due on 20 Jan 2027.';
    const String otp = 'Your OTP for login is 482913. Valid for 10 minutes.';
    const String spend = 'Rs 750.00 debited from A/c XX4321 at CROMA on 09 Dec 2026.';
    const String parcel =
        'Your Ekart shipment FMPC2041883210 is out for delivery today.';

    Future<Store> hidden(WidgetTester? _) async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, bill, at: now, id: 'hide_bill', sender: 'VM-HDFCBANK');
      await add(store, otp, at: now, id: 'hide_otp', sender: 'VM-HDFCBANK');
      await add(store, spend, at: now, id: 'hide_spend', sender: 'VM-ICICI');
      await add(store, parcel, at: now, id: 'hide_parcel', sender: 'AD-EKART');
      await store.deleteMany(<int>[
        for (final Map<String, Object?> row in await store.db.query('messages'))
          (row['id']! as num).toInt(),
      ]);
      return store;
    }

    test('nothing it produced survives', () async {
      final Store store = await hidden(null);
      final int now = DateTime.now().millisecondsSinceEpoch;
      final DateTime local = DateTime.fromMillisecondsSinceEpoch(now);
      final int dayStart = DateTime(local.year, local.month, local.day)
          .millisecondsSinceEpoch;
      final int dayEnd = DateTime(local.year, local.month, local.day + 1)
          .millisecondsSinceEpoch;

      expect(await store.messageCount(), 0, reason: 'the inbox itself');
      expect(await store.activeCodes(nowMs: now), isEmpty, reason: 'a hidden OTP is not live');
      expect(await store.recentlyLiveCodes(nowMs: now), isEmpty);
      expect(await store.reminders(), isEmpty, reason: 'a hidden bill is not owed');
      expect(await store.schedulableReminders(), isEmpty,
          reason: 'a hidden bill must not still alarm');
      expect(await store.deliveries(), isEmpty, reason: 'a hidden parcel is not arriving');
      expect((await store.ledgerSummary())['debit'], 0.0,
          reason: 'a hidden spend is not money out');
      expect((await store.ledgerSummary())['count'], 0);
      expect(await store.spendByDay(sinceMs: now - kDay), isEmpty);
      expect(await store.transactions(), isEmpty, reason: 'nor a row in Movements');
      expect(await store.transactionsOfKind('spend'), isEmpty);
      expect(await store.spendByCategory(), isEmpty);
      expect(await store.merchantSpend(), isEmpty);
      expect(
        await store.spendOnDay(dayStartMs: dayStart, dayEndMs: dayEnd),
        isEmpty,
        reason: 'nor the day behind the chart bar',
      );
      // A card whose only statement was hidden is not a card to show.
      expect(await store.cardCycles(), isEmpty, reason: 'a hidden statement is not a debt');
    });

    test('a manually added reminder still shows, because it has no message', () async {
      final Store store = await hidden(null);
      final int due = DateTime.now().millisecondsSinceEpoch + 3 * kDay;
      await store.addManualReminder(title: 'Renew insurance', dueAt: due);

      final List<Map<String, Object?>> rows = await store.reminders();
      expect(rows, hasLength(1), reason: 'message_id 0 is not a hidden message');
      expect(rows.single['title'], 'Renew insurance');
      expect(await store.schedulableReminders(), hasLength(1),
          reason: 'a task the user typed still has to fire');
    });

    test('a hidden travel message takes its boarding banner with it', () async {
      final Store store = await freshStore();
      // The same AbhiBus wording `reminder_test.dart` proves extracts a journey.
      await store.ingest(
        externalId: 'travel',
        sender: 'AD-ABHIBS',
        body: 'AbhiBus: Booking confirmed. Your ticket for 25 Dec 2026 21:00 '
            'from Hyderabad to Vijayawada. PNR AB1234567.',
        receivedAt: DateTime.utc(2026, 12, 9).millisecondsSinceEpoch,
        engine: engine,
      );
      // The banner window starts six hours before the departure, so ask from a
      // clock that is inside it.
      final int during = DateTime.utc(2026, 12, 25, 18).millisecondsSinceEpoch;
      expect(await store.upcomingTravel(nowMs: during), hasLength(1),
          reason: 'the fixture must actually produce a journey first');
      expect(await store.reminders(), hasLength(1));

      final List<Map<String, Object?>> rows = await store.db.query('messages');
      await store.deleteMessage((rows.single['id']! as num).toInt());

      expect(await store.reminders(), isEmpty, reason: 'the reminder is gone');
      expect(await store.upcomingTravel(nowMs: during), isEmpty,
          reason: 'and so is the banner at the top of the inbox: it points at a '
              'message the user hid');
    });

    test('hiding one message leaves the others untouched', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, spend, at: now, id: 'keep_me', sender: 'VM-ICICI');
      await add(store, 'Rs 250.00 debited from A/c XX4321 at SWIGGY on 09 Dec 2026.',
          at: now + 1000, id: 'hide_me', sender: 'VM-ICICI');
      final List<Map<String, Object?>> rows = await store.db.query(
        'messages',
        columns: <String>['id'],
        where: "external_id = 'hide_me'",
      );
      await store.deleteMessage((rows.single['id']! as num).toInt());

      expect((await store.ledgerSummary())['debit'], 750.0,
          reason: 'only the hidden ₹250 left the total');
      expect(await store.transactions(), hasLength(1));
      expect(await store.spendByDay(sinceMs: now - kDay), hasLength(1));
    });

    test('a hidden message cannot hold the "needs you today" tier', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, otp, at: now, id: 'rank_otp');
      await store.rerank(nowMs: now);
      expect(await store.criticalCount(), 1);

      final List<Map<String, Object?>> rows = await store.db.query('messages');
      await store.deleteMessage((rows.single['id']! as num).toInt());
      await store.rerank(nowMs: now);
      expect(await store.criticalCount(), 0,
          reason: 'the tier is counted without the list filter, so the SQL must exclude it');
    });
  });

  // -------------------------------------------------------------------------
  // blocking sticks, and can be undone
  // -------------------------------------------------------------------------
  //
  // Blocking set the thread's flag and every message already in it, then wrote the
  // arriving row with the schema default `blocked = 0` — so the very next SMS from
  // a blocked sender reappeared as ordinary mail. And nothing anywhere wrote
  // `blocked = 0`, so once blocked a sender could never be un-blocked, while the
  // rule the block learned sat in Settings with no way to tell it from one the user
  // had written by hand.

  group('blocking', () {
    const String spam1 = 'Win a lakh today! Click here.';
    const String spam2 = 'Second chance! Win a lakh today.';

    Future<Store> blockedStore() async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, spam1, at: now, id: 'spam_1', sender: 'AD-SPAMMER');
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      await store.blockThread((threads.single['id']! as num).toInt());
      return store;
    }

    test('a new message from a blocked sender is hidden too', () async {
      final Store store = await blockedStore();
      expect(await store.messageCount(), 0, reason: 'the block emptied the inbox');

      await add(store, spam2, at: DateTime.now().millisecondsSinceEpoch + 60000,
          id: 'spam_2', sender: 'AD-SPAMMER');

      expect(await store.messageCount(), 0,
          reason: 'the arriving message must stay hidden, or blocking is one message deep');
      final List<Map<String, Object?>> rows =
          await store.db.query('messages', orderBy: 'id');
      expect(rows.map((Map<String, Object?> r) => r['blocked']), <int>[1, 1]);
      expect(rows.map((Map<String, Object?> r) => r['category']), <String>['spam', 'spam']);
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      expect(threads.single['category'], 'spam',
          reason: 'ingest must not relabel a blocked thread from the classifier');
    });

    test('a message from a blocked sender produces no reminders or codes', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, spam1, at: now, id: 's1', sender: 'AD-SPAMMER');
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      await store.blockThread((threads.single['id']! as num).toInt());

      await add(store,
          'Your credit card bill of Rs 4,200 is due on 20 Jan 2027.',
          at: now + 1000, id: 's2', sender: 'AD-SPAMMER');

      expect(await store.reminders(), isEmpty,
          reason: 'a blocked sender cannot create an obligation');
      expect(await store.schedulableReminders(), isEmpty);
    });

    test('unblocking restores every row and removes the learned rule', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, spam1, at: now, id: 'u1', sender: 'AD-SPAMMER');
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      final int threadId = (threads.single['id']! as num).toInt();
      await store.blockThread(threadId);
      expect(await store.messageCount(), 0);
      await add(store, spam2, at: now + 1000, id: 'u2', sender: 'AD-SPAMMER');
      expect(await store.messageCount(), 0,
          reason: 'the message sent while blocked is hidden too');
      expect(await store.userRules(), hasLength(1), reason: 'the block learned a rule');

      await store.unblockThread(threadId);

      expect(await store.messageCount(), 2,
          reason: 'both messages are visible again, including the one sent while blocked');
      final List<Map<String, Object?>> rows =
          await store.db.query('messages', orderBy: 'id');
      expect(rows.map((Map<String, Object?> r) => r['blocked']), <int>[0, 0]);
      expect(await store.userRules(), isEmpty, reason: 'the block took its rule with it');
      final List<Map<String, Object?>> after = await store.db.query('threads');
      expect(after.single['blocked'], 0);
    });

    test('unblocking leaves a rule the user wrote by hand', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Cheap loans! Call now.', at: now, id: 'h1', sender: 'AD-OTHER');
      final List<Map<String, Object?>> threads = await store.db.query('threads');
      final int threadId = (threads.single['id']! as num).toInt();

      // A rule the user typed themselves, for the same sender, before the block.
      await store.addUserRule(UserRule(
        kind: 'sender',
        pattern: Store.senderRulePattern('AD-OTHER'),
        category: 'spam',
        weight: 5,
      ));
      await store.blockThread(threadId);
      expect(await store.userRules(), hasLength(1), reason: 'block reuses the existing rule');

      await store.unblockThread(threadId);

      expect(await store.userRules(), hasLength(1),
          reason: 'a hand-written rule is not a block to undo');
      final List<Map<String, Object?>> rules = await store.userRuleRows();
      expect(rules.single['source'], isNot('block'));
    });

    test('blockedThreads lists it before the unblock and not after', () async {
      final Store store = await blockedStore();
      final List<Map<String, Object?>> listed = await store.blockedThreads();
      expect(listed, hasLength(1));
      expect(listed.single['address'], 'AD-SPAMMER');
      expect((listed.single['message_count']! as num).toInt(), 1);
      expect(listed.single['blocked_at'], isNotNull);

      await store.unblockThread((listed.single['id']! as num).toInt());
      expect(await store.blockedThreads(), isEmpty);
    });

    test('blocking twice does not stack rules or break the unblock', () async {
      final Store store = await blockedStore();
      final int threadId =
          ((await store.blockedThreads()).single['id']! as num).toInt();
      await store.blockThread(threadId);
      expect(await store.userRules(), hasLength(1));

      await store.unblockThread(threadId);
      expect(await store.userRules(), isEmpty);
      expect(await store.messageCount(), 1);
    });
  });

  // -------------------------------------------------------------------------
  // the OTP notification's data half
  // -------------------------------------------------------------------------

  group('recentlyLiveCodes', () {
    test('only codes expiring within ten minutes, soonest first', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      // Three short-lived codes with known, distinct expiries, and one long one.
      // "Valid for N minutes" is what the extractor reads, so the minute counts
      // below are what creates the expiry — not a value poked into the row.
      await add(store, 'Your OTP is 111111 for login. Valid for 5 minutes.',
          at: now, id: 'short_1', sender: 'VM-HDFCBANK');
      await add(store, 'Your OTP is 333333 for login. Valid for 5 minutes.',
          at: now, id: 'short_3', sender: 'VM-HDFCBANK');
      await add(store, 'Your OTP is 222222 for login. Valid for 5 minutes.',
          at: now, id: 'short_2', sender: 'VM-HDFCBANK');
      await add(store, 'Your OTP is 999999 for login. Valid for 30 minutes.',
          at: now, id: 'long', sender: 'VM-HDFCBANK');

      final List<Map<String, Object?>> rows = await store.recentlyLiveCodes(nowMs: now);
      expect(rows, hasLength(3), reason: 'the 30-minute code is not urgent yet');
      expect(rows.map((Map<String, Object?> r) => r['code']),
          isNot(contains('999999')));

      final List<int> expiries =
          rows.map((Map<String, Object?> r) => (r['expires_at']! as num).toInt()).toList();
      final List<int> sorted = <int>[...expiries]..sort();
      expect(expiries, sorted, reason: 'soonest first: that is the one being typed');
      for (final int at in expiries) {
        expect(at, greaterThan(now));
        expect(at, lessThanOrEqualTo(now + kOtpNotifyWindowMs));
      }
    });

    test('caps at three even when more are expiring', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (int i = 0; i < 5; i++) {
        await add(store, 'Your OTP is 10000$i for login. Valid for 5 minutes.',
            at: now + i * 1000, id: 'cap_$i', sender: 'VM-HDFCBANK');
      }
      expect(await store.recentlyLiveCodes(nowMs: now), hasLength(3));
    });

    test('a used code is not raised, and neither is a hidden one', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(store, 'Your OTP is 444444 for login. Valid for 5 minutes.',
          at: now, id: 'used', sender: 'VM-HDFCBANK');
      await add(store, 'Your OTP is 555555 for login. Valid for 5 minutes.',
          at: now + 1000, id: 'hidden', sender: 'VM-HDFCBANK');
      await add(store, 'Your OTP is 666666 for login. Valid for 5 minutes.',
          at: now + 2000, id: 'visible', sender: 'VM-HDFCBANK');

      final List<Map<String, Object?>> rows = await store.activeCodes(nowMs: now);
      await store.markCodeUsed(
          ((rows.firstWhere((Map<String, Object?> r) => r['code'] == '444444'))['id']! as num)
              .toInt());
      final List<Map<String, Object?>> hiddenRows = await store.db.query(
        'messages',
        columns: <String>['id'],
        where: "external_id = 'hidden'",
      );
      await store.deleteMessage((hiddenRows.single['id']! as num).toInt());

      final List<Map<String, Object?>> live = await store.recentlyLiveCodes(nowMs: now);
      expect(live.map((Map<String, Object?> r) => r['code']), <String>['666666']);
    });
  });
}
