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
}
