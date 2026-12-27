/// Tests for the 1.10 improvements: corrections, movement ids, assignment,
/// manual settlement, reminder timing, account labels, filters, CSV and
/// background ingest. Real SQLite, never a mock store.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/background.dart';
import 'package:smsgrid/src/core/bank_names.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';

late RulesEngine engine;
late String rulesJson;

const int kDay = 86400000;

Future<Store> tempStore(String name) async {
  final Directory dir = await Directory.systemTemp.createTemp('sgrid_$name');
  addTearDown(() => dir.delete(recursive: true));
  final Store s = await Store.open(path: '${dir.path}/t.db');
  addTearDown(s.close);
  return s;
}

Future<bool> add(
  Store s,
  String body, {
  String sender = 'VM-HDFCBK',
  int? at,
  String? id,
  String? sim,
}) {
  final int now = at ?? DateTime.now().millisecondsSinceEpoch;
  return s.ingest(
    externalId: id ?? 'x_${body.hashCode}_$now',
    sender: sender,
    body: body,
    receivedAt: now,
    engine: engine,
    sim: sim,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    rulesJson = File('assets/rules.json').readAsStringSync();
    engine = RulesEngine.fromJsonString(rulesJson);
  });

  group('transaction corrections', () {
    test('edit category, merchant and kind; manual marks the row so repair skips it',
        () async {
      final Store s = await tempStore('edit');
      await add(s, 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
          id: 'a');
      final Map<String, Object?> row = (await s.transactions()).single;
      final int id = (row['id'] as num).toInt();
      expect(row['category'], 'food');

      expect(
        await s.updateTransaction(id, category: 'shopping', merchant: 'My Shop', kind: 'transfer'),
        isTrue,
      );
      final Map<String, Object?> edited = (await s.transactions()).single;
      expect(edited['category'], 'shopping');
      expect(edited['merchant'], 'My Shop');
      expect(edited['kind'], 'transfer');
      expect((edited['manual'] as num).toInt(), 1);
      // A transfer is not spending.
      expect(await s.spendByCategory(), isEmpty);
    });

    test('exclude removes the row from totals and lists; undo restores it',
        () async {
      final Store s = await tempStore('exclude');
      await add(s, 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
          id: 'a');
      final int id = ((await s.transactions()).single['id'] as num).toInt();
      expect(((await s.ledgerSummary())['debit'] as num).toDouble(), 250.0);
      expect((await s.messages()).single, isNotNull);

      await s.setTransactionExcluded(id, true);
      expect(((await s.ledgerSummary())['debit'] as num).toDouble(), 0.0);
      expect(await s.transactions(), isEmpty);
      expect((await s.filteredTotals(category: 'food')).count, 0);
      // The message itself is still in the inbox.
      expect(await s.messageCount(), 1);

      await s.setTransactionExcluded(id, false);
      expect(((await s.ledgerSummary())['debit'] as num).toDouble(), 250.0);
      expect(await s.transactions(), hasLength(1));
    });

    test('a learned merchant category applies to later messages', () async {
      final Store s = await tempStore('learn');
      await add(s, 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
          at: DateTime.now().millisecondsSinceEpoch - 1000, id: 'one');
      await s.learnMerchantCategory('SWIGGY', 'utilities');
      await add(s, 'Rs 300 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 4,700.',
          id: 'two');
      final List<Map<String, Object?>> rows = await s.transactions();
      expect(rows, hasLength(2));
      final Map<String, Object?> newest = rows.first;
      expect(newest['category'], 'utilities');
    });

    test('CSV quotes commas and carries the source sender', () async {
      final Store s = await tempStore('csv');
      await add(s, 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
          id: 'a');
      final int id = ((await s.transactions()).single['id'] as num).toInt();
      await s.updateTransaction(id, merchant: 'A, B "C"');
      final String csv = await s.transactionsCsv();
      expect(csv.split('\n').first,
          'date,direction,kind,amount,currency,merchant,category,account,bank,instrument,balance,available_limit,due_amount,cash_flow,source');
      expect(csv, contains('"A, B ""C"""'));
      expect(csv, contains(',VM-HDFCBK'));
    });
  });

  group('spend summary', () {
    test('spendByMonth groups local months and spendBetween scopes a month',
        () async {
      final Store s = await tempStore('months');
      final DateTime now = DateTime.now();
      final int jan = DateTime(now.year, 1, 10, 12).millisecondsSinceEpoch;
      final int feb = DateTime(now.year, 2, 10, 12).millisecondsSinceEpoch;
      await add(s, 'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
          at: jan, id: 'jan');
      await add(s, 'Rs 400 debited from A/c XX1234 at ZEPTO. Avl Bal: Rs 4,600.',
          at: feb, id: 'feb');
      final List<Map<String, Object?>> months =
          await s.spendByMonth(sinceMs: DateTime(now.year, 1, 1).millisecondsSinceEpoch);
      expect(months, hasLength(2));
      expect(months.first['amount'], 100.0);
      expect(months.last['amount'], 400.0);
      final int febStart = DateTime(now.year, 2, 1).millisecondsSinceEpoch;
      final int marStart = DateTime(now.year, 3, 1).millisecondsSinceEpoch;
      final List<Map<String, Object?>> rows =
          await s.spendBetween(startMs: febStart, endMs: marStart);
      expect(rows.single['amount'], 400.0);
    });
  });

  group('card payments', () {
    test('movement_id is written and distinct movements both count', () async {
      final Store s = await tempStore('movement');
      // A statement and two genuine ₹5,000 payments with different balances.
      await add(s, 'ICICI Bank Credit Card XX5005 statement generated. Total Amount Due Rs 20,000. Due date ${_dueIn(10)}.',
          sender: 'AD-ICICIB', at: DateTime.now().millisecondsSinceEpoch - kDay, id: 'bill');
      await add(s, 'Rs 5,000 debited from A/c XX1234 towards ICICI Bank Credit Card XX5005 payment. Avl Bal Rs 44,000.',
          sender: 'VM-ICICIB', at: DateTime.now().millisecondsSinceEpoch - 3 * 3600000, id: 'p1');
      await add(s, 'Rs 5,000 debited from A/c XX1234 towards ICICI Bank Credit Card XX5005 payment. Avl Bal Rs 39,000.',
          sender: 'VM-ICICIB', at: DateTime.now().millisecondsSinceEpoch - 2 * 3600000, id: 'p2');
      final List<Map<String, Object?>> rows =
          await s.db.query('card_payments', orderBy: 'id');
      expect(rows, hasLength(2));
      expect(rows.every((Map<String, Object?> r) => r['movement_id'] != null), isTrue);
      expect(rows[0]['movement_id'], isNot(rows[1]['movement_id']));
      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((card['paid'] as num).toDouble(), 10000.0);
      expect((card['outstanding'] as num).toDouble(), 10000.0);
    });

    test('an unmatched repayment can be assigned to a real card', () async {
      final Store s = await tempStore('assign');
      final int now = DateTime.now().millisecondsSinceEpoch;
      await s.db.insert('cards', <String, Object?>{
        'issuer': 'icici', 'last4': '5005', 'created_at': now,
      });
      final int namedId = await s.db.insert('cards', <String, Object?>{
        'issuer': 'icici', 'last4': '2000', 'created_at': now,
      });
      final int ghostId = await s.db.insert('cards', <String, Object?>{
        'issuer': 'icici', 'last4': null, 'created_at': now,
      });
      await s.db.insert('card_bills', <String, Object?>{
        'card_id': namedId, 'cycle_key': _cycle(now), 'due_amount': 20000.0,
        'due_at': now + 5 * kDay, 'updated_at': now,
      });
      final int payId = await s.db.insert('card_payments', <String, Object?>{
        'card_id': ghostId, 'cycle_key': _cycle(now), 'amount': 5000.0,
        'paid_at': now, 'source': 'bank', 'dedupe_key': 'legacy1',
        'message_id': null, 'balance': null, 'balance_account': null,
        'cash_at': now, 'cash_message_id': null, 'movement_id': 'mv_old', 'manual': 0,
      });
      expect((await s.unattributedPayments())?.count, 1);
      expect((await s.unattributedPaymentRows()).single['issuer'], 'icici');
      expect(await s.cardsWithTails(), hasLength(2));
      expect(await s.assignCardPayment(payId, namedId), isTrue);
      expect(await s.unattributedPayments(), isNull);
      final List<Map<String, Object?>> cycles = await s.cardCycles();
      final Map<String, Object?> named =
          cycles.firstWhere((Map<String, Object?> c) => c['last4'] == '2000');
      expect((named['paid'] as num).toDouble(), 5000.0);
      expect((named['outstanding'] as num).toDouble(), 15000.0);
    });

    test('settleCardCycle records the outstanding once as a manual payment',
        () async {
      final Store s = await tempStore('settle');
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int cardId = await s.db.insert('cards', <String, Object?>{
        'issuer': 'hdfc', 'last4': '1234', 'created_at': now,
      });
      final String cycle = _cycle(now);
      await s.db.insert('card_bills', <String, Object?>{
        'card_id': cardId, 'cycle_key': cycle, 'due_amount': 10000.0,
        'due_at': now + 5 * kDay, 'updated_at': now,
      });
      final double? paid = await s.settleCardCycle(cardId, cycle);
      expect(paid, 10000.0);
      expect(await s.settleCardCycle(cardId, cycle), isNull,
          reason: 'a settled cycle must not be settled twice');
      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((card['paid'] as num).toDouble(), 10000.0);
      expect((card['outstanding'] as num).toDouble(), 0.0);
      final List<Map<String, Object?>> payments =
          await s.cardPaymentsFor(cardId, cycle);
      expect(payments.single['source'], 'manual');
      expect((payments.single['manual'] as num).toInt(), 1);
    });
  });

  group('reminders', () {
    test('lead time controls notify_at and can be changed later', () async {
      final Store s = await tempStore('lead');
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int due = now + 5 * kDay;
      final int id = await s.addManualReminder(
        title: 'Rent',
        dueAt: due,
        leadMinutes: 60,
      );
      Map<String, Object?> row =
          (await s.db.query('reminders', where: 'id = ?', whereArgs: <Object?>[id])).single;
      expect(((row['notify_at'] as num).toInt() - due).abs(), 3600000);
      expect((row['lead_minutes'] as num).toInt(), 60);

      await s.updateReminder(id, leadMinutes: 4320);
      row = (await s.db.query('reminders', where: 'id = ?', whereArgs: <Object?>[id])).single;
      expect(((row['notify_at'] as num).toInt() - due).abs(), 4320 * 60000);
    });

    test('a monthly reminder spawns exactly one next occurrence', () async {
      final Store s = await tempStore('repeat');
      final DateTime due = DateTime.now().add(const Duration(days: 3));
      final int dueMs = DateTime(due.year, due.month, due.day, 9).millisecondsSinceEpoch;
      final int id = await s.addManualReminder(
        title: 'Wi-Fi bill',
        dueAt: dueMs,
        recurrence: 'monthly',
      );
      await s.setReminderStatus(id, 'done');
      final List<Map<String, Object?>> pending = await s.reminders();
      expect(pending, hasLength(1));
      final int nextDue = (pending.single['due_at'] as num).toInt();
      final DateTime nd = DateTime.fromMillisecondsSinceEpoch(nextDue);
      final DateTime orig = DateTime.fromMillisecondsSinceEpoch(dueMs);
      expect(nd.month, orig.month == 12 ? 1 : orig.month + 1);
      expect(nd.day, orig.day);
      expect(pending.single['recurrence'], 'monthly');
      // Running the catch-up pass again creates nothing new.
      expect(await s.advanceRecurringReminders(), 0);
      expect(await s.reminders(), hasLength(1));
    });
  });

  group('account labels and bank names', () {
    test('bankFromBody names a bank the sender brand could not', () async {
      final Store s = await tempStore('bank');
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(s,
          'HDFC Bank: Rs 500 debited from your account XX8899. Avl Bal Rs 10,000.',
          sender: 'AX-UNKNOW', at: now, id: 'unknown-sender');
      final List<Map<String, Object?>> accounts = await s.latestBalances();
      expect(accounts, hasLength(1));
      expect(accounts.single['label'], 'HDFC ••8899');
      expect(bankFromBody('something from ICICI Bank'), 'ICICI');
    });

    test('an account can be renamed and the custom label wins', () async {
      final Store s = await tempStore('rename');
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(s, 'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal Rs 5,000.',
          at: now, id: 'a');
      Map<String, Object?> account = (await s.latestBalances()).single;
      final String key = account['account_key'] as String;
      await s.setAccountLabel(key, 'Salary account');
      account = (await s.latestBalances()).single;
      expect(account['label'], 'Salary account');
      await s.setAccountLabel(key, '');
      account = (await s.latestBalances()).single;
      expect(account['label'], account['default_label']);
    });
  });

  group('search filters and SIM labels', () {
    test('date and amount filters narrow messages and their total', () async {
      final Store s = await tempStore('filters');
      final int old = DateTime.now().millisecondsSinceEpoch - 10 * kDay;
      final int recent = DateTime.now().millisecondsSinceEpoch - kDay;
      await add(s, 'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal Rs 5,000.',
          at: old, id: 'old');
      await add(s, 'Rs 900 debited from A/c XX1234 at ZEPTO. Avl Bal Rs 4,100.',
          at: recent, id: 'new');
      final int since = DateTime.now().millisecondsSinceEpoch - 3 * kDay;
      expect((await s.messages(sinceMs: since)).single['sender'], isNotNull);
      expect((await s.messages(sinceMs: since)), hasLength(1));
      expect((await s.messages(minAmount: 500)).single['txn_amount'], 900.0);
      expect((await s.messages(maxAmount: 500)).single['txn_amount'], 100.0);
      expect(await s.messageTotal(minAmount: 500), 1);
      expect(await s.messageTotal(sinceMs: since), 1);
    });

    test('a message keeps its SIM label', () async {
      final Store s = await tempStore('sim');
      await add(s, 'Hello from SIM two', sender: '+919876543210', id: 'sim2', sim: 'SIM 2');
      final Map<String, Object?> row = (await s.messages()).single;
      expect(row['sim'], 'SIM 2');
    });
  });

  group('background ingest', () {
    test('parses queued SMS, posts one OTP and one message, syncs widget', () async {
      final Store s = await tempStore('bg');
      final int now = DateTime.now().millisecondsSinceEpoch;
      final List<Map<String, Object?>> codeCalls = <Map<String, Object?>>[];
      final List<Map<String, Object?>> msgCalls = <Map<String, Object?>>[];
      final List<List<Map<String, Object?>>> syncCalls = <List<Map<String, Object?>>>[];
      final List<Map<String, Object?>> widgetCalls = <Map<String, Object?>>[];
      int done = 0;
      final List<Map<String, Object?>> queue = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'otp_1',
          'address': 'VM-HDFCBK',
          'body': '482913 is your OTP for net banking login. Valid for 10 minutes.',
          'date': now,
        },
        <String, Object?>{
          'id': 'plain_1',
          'address': '+919840000000',
          'body': 'Dinner at 8?',
          'date': now,
        },
      ];
      await runBackgroundIngestForTest(
        store: s,
        loadRules: () async => rulesJson,
        drain: () async => queue,
        notifyCode: (Map<String, Object?> c) async => codeCalls.add(c),
        notifyMessage: (Map<String, Object?> c) async => msgCalls.add(c),
        sync: (List<Map<String, Object?>> a) async => syncCalls.add(a),
        updateWidget: (Map<String, Object?> w) async => widgetCalls.add(w),
        onDone: () => done++,
      );
      expect(done, 1);
      expect(await s.messageCount(), 2);
      expect(codeCalls, hasLength(1));
      expect(codeCalls.single['body'], contains('482913'));
      expect(msgCalls, hasLength(1));
      expect(msgCalls.single['body'], 'Dinner at 8?');
      expect(widgetCalls, hasLength(1));
      expect(widgetCalls.single['code'], '482913');
      expect(syncCalls, hasLength(1));
      // A second process queuing the same OTP does not ring it again.
      await runBackgroundIngestForTest(
        store: s,
        loadRules: () async => rulesJson,
        drain: () async => <Map<String, Object?>>[queue.first],
        notifyCode: (Map<String, Object?> c) async => codeCalls.add(c),
        notifyMessage: (Map<String, Object?> c) async => msgCalls.add(c),
        sync: (List<Map<String, Object?>> a) async {},
        updateWidget: (Map<String, Object?> w) async {},
      );
      expect(codeCalls, hasLength(1));
    });
  });

  test('backup passphrase strength label', () {
    expect(passphraseStrength('').label, isNot('Strong'));
  });
}

String _dueIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${d.year}';
}

String _cycle(int ms) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${d.year}-${d.month.toString().padLeft(2, '0')}';
}
