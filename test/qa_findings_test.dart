/// The five defects an independent QA pass found, pinned so they cannot come back.
///
/// Each string here is one QA actually ran against the code and reported as wrong.
/// They are reproduced exactly — not paraphrased into something the parser already
/// handles — because the whole value of an outside review is the wordings the author
/// did not think of.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/money.dart' as money;
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('D2: the owner\'s own words are not evidence about their money', () {
    test('a sent message produces no transaction, code, reminder or delivery', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      // The four QA cases, all sent by the owner rather than received.
      final Map<String, String> sent = <String, String>{
        'money': 'I paid Rs 4,500 for the tickets, send me your half.',
        'bank': 'Rs 6,000 debited from A/c XX9081 towards credit card payment was the '
            'message I got, right?',
        'code': 'is 482913 your OTP? That looks like a scam, do not share it.',
        'bill': 'Remember the credit card bill of Rs 8,420 is due on 18-Dec-26.',
      };

      int i = 0;
      for (final MapEntry<String, String> e in sent.entries) {
        await s.ingest(
          externalId: 'sent_$i',
          sender: '+919845012345',
          body: e.value,
          receivedAt: now - i * 60000,
          direction: 'out',
          read: true,
          engine: engine,
        );
        i++;
      }

      expect((await s.db.query('transactions')).length, 0,
          reason: 'a text about splitting a bill must not move the passbook');
      expect((await s.db.query('codes')).length, 0,
          reason: 'quoting an OTP to a friend must not arm a countdown');
      expect((await s.db.query('reminders')).length, 0,
          reason: 'a note to a friend must not become an alarm');
      expect((await s.db.query('deliveries')).length, 0);

      final Map<String, Object?> ledger = await s.ledgerSummary();
      expect((ledger['cash_net'] as num).toDouble(), 0.0,
          reason: 'the hero must not move because of something the owner wrote');

      // The rows themselves are still stored: the conversation is the point.
      expect(await s.messageCount(), 4);
    });

    test('the same words received still do move the passbook', () async {
      // The guard is on direction, not on the wording: the whole classifier has to
      // keep working for messages that really were received.
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);

      await s.ingest(
        externalId: 'sms_1',
        sender: 'VM-HDFCBK',
        body: 'Rs 4,500.00 debited from A/c XX4321 at MAKEMYTRIP. Avl Bal INR 20,000.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: engine,
      );
      expect((await s.db.query('transactions')).length, 1);
    });
  });

  group('D3: a card limit alert is not a bank debit', () {
    test('a future "will be debited" is not a movement', () {
      const String alert = 'Rs 94,501 is available on your ICICI Credit Card XX4417 '
          'as on 08-Dec-26. Bill will be debited from your account on the due date.';
      expect(money.isCashFlow(alert), isFalse,
          reason: 'the debit is announced for later; nothing has left the bank yet');
    });

    test('a standing instruction is not a movement', () {
      const String alert = 'Your ICICI Credit Card XX4417 has Rs 94,501 available of '
          'Rs 1,00,000. Statement sent to your email, debited from account as per '
          'standing instruction.';
      expect(money.isCashFlow(alert), isFalse);
    });

    test('the available limit is not the amount either', () {
      const String alert = 'Rs 94,501 is available on your ICICI Credit Card XX4417 '
          'as on 08-Dec-26. Bill will be debited from your account on the due date.';
      final money.Transaction? t = money.extractTransaction(alert, nowMs: 0);
      expect(t?.amount, isNot(94501.0),
          reason: 'an available limit is not money that moved');
    });

    test('a real past debit is still a movement', () {
      expect(
        money.isCashFlow('Rs 6,000.00 debited from A/c XX4321 towards credit card payment. '
            'Avl Bal INR 44,000.'),
        isTrue,
      );
    });
  });

  group('D4: a fused card brand is still a card', () {
    test('a refund to a OneCard account is card-side', () {
      expect(
        money.isCashFlow('Refund of Rs 500 credited to your OneCard account on 08-Dec-26.'),
        isFalse,
        reason: 'a card refund must not inflate bank income',
      );
    });

    test('a OneCard statement is card-side', () {
      expect(
        money.isCashFlow('Your OneCard account statement for Nov 2026 is ready. '
            'Total due Rs 4,200.'),
        isFalse,
      );
    });
  });

  group('D7: every read filters through the live check', () {
    test('a hidden message is gone from its sender conversation too', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      await s.ingest(
        externalId: 'sms_1',
        sender: 'VM-HDFCBK',
        body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
        receivedAt: now - 60000,
        engine: engine,
      );
      await s.ingest(
        externalId: 'sms_2',
        sender: 'VM-HDFCBK',
        body: 'Rs 700.00 debited from A/c XX4321 at SHOP. Avl Bal INR 8,800.',
        receivedAt: now,
        engine: engine,
      );

      expect(await s.messagesFromSender('VM-HDFCBK'), hasLength(2));
      final int first = ((await s.db.query('messages',
              where: 'external_id = ?', whereArgs: <Object?>['sms_1']))
          .single['id']! as num)
          .toInt();
      await s.deleteMessage(first);

      // The inbox says the message is gone, so the conversation must agree. Before
      // this, one tap into the sender brought it back and the two screens
      // contradicted each other.
      expect(await s.messagesFromSender('VM-HDFCBK'), hasLength(1));
    });

    test('a hidden message has no transaction and no rank signals', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      await s.ingest(
        externalId: 'sms_1',
        sender: 'VM-HDFCBK',
        body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: engine,
      );
      final int id = ((await s.db.query('messages')).single['id']! as num).toInt();

      expect(await s.transactionFor(id), isNotNull);
      expect(await s.signalsFor(id), isNotNull);

      await s.deleteMessage(id);

      expect(await s.transactionFor(id), isNull,
          reason: 'the money row went with the message');
      expect(await s.signalsFor(id), isNull,
          reason: 'a hidden message has no rank signals to explain');
      expect(await s.liveMessage(id), isNull,
          reason: 'the card detail page must not open a hidden SMS');
    });

    test('a blocked sender has no message to open, hidden or not', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      await s.ingest(
        externalId: 'sms_1',
        sender: 'AD-SPAMMER',
        body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: engine,
      );
      final Map<String, Object?> row = (await s.db.query('messages')).single;
      final int id = (row['id']! as num).toInt();
      final int threadId = (row['thread_id']! as num).toInt();

      expect(await s.liveMessage(id), isNotNull);

      // Blocking is not hiding: the row is still `deleted = 0`, so a read that only
      // checks `deleted` still opened the message — while every total had already
      // dropped its money. That is the blocked half of the same leak.
      await s.blockThread(threadId);
      expect(await s.liveMessage(id), isNull,
          reason: 'a blocked sender\'s SMS must not open from a card row either');
      expect(await s.transactionFor(id), isNull,
          reason: 'and its money must not resolve');
    });
  });

  group('D8: a restated debit folds, two real payments do not', () {
    test('the same debit announced twice on two days is one payment', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;

      // A bill first, so the card exists with a tail and both alerts resolve to it.
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      // The same debit, announced on two days: a bank re-sending its alert. Both
      // messages state the same balance after the money left, which is what makes
      // them one movement rather than two.
      for (final (String id, int day) in <(String, int)>[('a', 0), ('b', 2)]) {
        await s.ingest(
          externalId: 'debit_$id',
          sender: 'VM-ICICIB',
          body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
              'payment. Avl Bal INR 44,000.',
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }

      expect(await s.db.query('card_payments'), hasLength(1),
          reason: 'one movement, announced twice');
      expect((await s.cardCycles()).single['paid'] as num, 6000.0);
    });

    test('two genuine payments of the same amount keep both balances', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      // Two real payments of ₹500, each with its own balance, one day apart. The
      // running balance is lower after the second, which is exactly the difference
      // between this and a restatement.
      for (final (String id, int day, String bal) in <(String, int, String)>[
        ('a', 0, '9,000'),
        ('b', 1, '8,500'),
      ]) {
        await s.ingest(
          externalId: 'pay_$id',
          sender: 'VM-ICICIB',
          body: 'Rs 500.00 debited from A/c XX4321 towards ICICI Credit Card '
              'payment. Avl Bal INR $bal.',
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }
      expect(await s.db.query('card_payments'), hasLength(2),
          reason: 'two real payments, not one');
      expect((await s.cardCycles()).single['paid'] as num, 1000.0);
    });

    test('without a balance the payment stands rather than being dropped', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      for (final (String id, int day) in <(String, int)>[('a', 0), ('b', 1)]) {
        await s.ingest(
          externalId: 'nobal_$id',
          sender: 'VM-ICICIB',
          body: 'Rs 500.00 debited from A/c XX4321 towards ICICI Credit Card '
              'payment.',
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }
      // Nothing to distinguish them, so both count: losing a real payment is the
      // worse error of the two.
      expect(await s.db.query('card_payments'), hasLength(2));
    });

    // The fold and the ledger are two different tables. `card_payments` folding to
    // one row does not stop `transactions` counting the second alert's money, and
    // the Money hero sums `transactions.cash_flow`. QA was probing exactly this
    // when its run was cut off; the answer was that it was broken.
    test('a folded restatement moves cash once, not twice', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      for (final (String id, int day) in <(String, int)>[('a', 0), ('b', 2)]) {
        await s.ingest(
          externalId: 'fold_$id',
          sender: 'VM-ICICIB',
          body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
              'payment. Avl Bal INR 44,000.',
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }

      expect(await s.db.query('card_payments'), hasLength(1));
      // One movement announced twice is 6,000 out, not 12,000.
      expect(((await s.ledgerSummary())['cash_net'] as num).toDouble(), -6000.0);
      final List<Map<String, Object?>> flows = await s.db.query(
        'transactions',
        columns: <String>['id'],
        where: 'cash_flow = 1',
      );
      expect(flows, hasLength(1),
          reason: 'the folded alert keeps its row but stops moving cash');
    });

    test('the fold holds however many times the bank repeats it', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      for (final (String id, int day) in <(String, int)>[
        ('a', 0),
        ('b', 1),
        ('c', 3),
      ]) {
        await s.ingest(
          externalId: 'three_$id',
          sender: 'VM-ICICIB',
          body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
              'payment. Avl Bal INR 44,000.',
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }
      expect(await s.db.query('card_payments'), hasLength(1));
      expect(((await s.ledgerSummary())['cash_net'] as num).toDouble(), -6000.0);
    });

    test('a real payment between two restatements is not swallowed', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      final int at = DateTime.utc(2026, 12, 1).millisecondsSinceEpoch;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      // 6,000 announced; a genuine 500; the same 6,000 announced again with its
      // original balance. Two payments, not one and not three.
      for (final (String id, int hours, String amt, String bal)
          in <(String, int, String, String)>[
        ('a', 0, '6,000.00', '44,000'),
        ('mid', 12, '500.00', '43,500'),
        ('c', 72, '6,000.00', '44,000'),
      ]) {
        await s.ingest(
          externalId: 'mixed_$id',
          sender: 'VM-ICICIB',
          body: 'Rs $amt debited from A/c XX4321 towards ICICI Credit Card '
              'payment. Avl Bal INR $bal.',
          receivedAt: at + hours * 3600000,
          engine: engine,
        );
      }
      final List<Map<String, Object?>> pays = await s.db.query('card_payments');
      expect(pays, hasLength(2));
      expect(
        pays.fold<double>(
            0, (double a, Map<String, Object?> r) => a + (r['amount'] as num).toDouble()),
        6500.0,
      );
      expect(((await s.ledgerSummary())['cash_net'] as num).toDouble(), -6500.0);
    });

    // QA's N1: the answer must not depend on which of the two SMS arrived first.
    // The card issuer's confirmation landing before the bank's debit used to fold the
    // debit, zero its cash, and leave the month with 0 for a real 6,000 movement.
    test('a two-sided payment nets out the same in either arrival order', () async {
      const String bank = 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit '
          'Card payment. Avl Bal INR 44,000.';
      const String card =
          'Payment of Rs 6,000.00 received on your ICICI Credit Card XX5005. Thank you.';
      const int at = 1790000000000;

      Future<Map<String, Object?>> run(bool bankFirst) async {
        // A UNIQUE FILE, not `inMemoryDatabasePath`. sqflite's in-memory path is one
        // shared database per process, so the second open inherited the first run's
        // rows and every insert in it was a duplicate that changed nothing — the
        // test passed with the bug restored. This is the trap: a "regression test"
        // that cannot fail is worse than no test, because it buys false confidence.
        final String dir = Directory.systemTemp.createTempSync('n1').path;
        final Store s = await Store.open(path: '$dir/db.sqlite');
        addTearDown(() async {
          await s.close();
          try {
            Directory(dir).deleteSync(recursive: true);
          } catch (_) {}
        });
        await s.ingest(
          externalId: 'bill',
          sender: 'AD-ICICIB',
          body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
              'Due date 25-12-2026.',
          receivedAt: at - 86400000,
          engine: engine,
        );
        await s.ingest(
          externalId: bankFirst ? 'one' : 'two',
          sender: 'VM-ICICIB',
          body: bank,
          receivedAt: bankFirst ? at : at + 3600000,
          engine: engine,
        );
        await s.ingest(
          externalId: bankFirst ? 'two' : 'one',
          sender: 'AD-ICICIB',
          body: card,
          receivedAt: bankFirst ? at + 3600000 : at,
          engine: engine,
        );
        return s.ledgerSummary();
      }

      final Map<String, Object?> cardFirst = await run(false);
      final Map<String, Object?> bankFirst = await run(true);

      // Whatever the order, one 6,000 movement left the bank, and the tile under the
      // hero says the same number the hero does.
      expect((cardFirst['cash_net'] as num).toDouble(), -6000.0);
      expect((bankFirst['cash_net'] as num).toDouble(), -6000.0);
      expect((cardFirst['card_payments'] as num).toDouble(), 6000.0);
      expect((bankFirst['card_payments'] as num).toDouble(), 6000.0);
    });

    // QA's N5: a salary or refund between two identical payments restores the
    // balance, so the balance line alone cannot tell them apart — the intervening
    // credit is what separates "the same debit twice" from "two real payments".
    test('two real payments stay two when a credit lands between them', () async {
      final Store s = await Store.open(path: inMemoryDatabasePath);
      addTearDown(s.close);
      const int at = 1790000000000;
      await s.ingest(
        externalId: 'bill',
        sender: 'AD-ICICIB',
        body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
            'Due date 25-12-2026.',
        receivedAt: at - 86400000,
        engine: engine,
      );
      for (final (String id, int day, String body) in <(String, int, String)>[
        ('p1', 0,
            'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
                'Avl Bal INR 44,000.'),
        ('salary', 1,
            'Rs 6,000.00 credited to A/c XX4321 by NEFT. Avl Bal INR 50,000.'),
        ('p2', 2,
            'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
                'Avl Bal INR 44,000.'),
      ]) {
        await s.ingest(
          externalId: id,
          sender: 'VM-ICICIB',
          body: body,
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }
      expect(await s.db.query('card_payments'), hasLength(2),
          reason: 'a credit in between means these are two payments, not a repeat');
      expect(((await s.ledgerSummary())['cash_net'] as num).toDouble(), -6000.0,
          reason: '-6,000 -6,000 paid, +6,000 salary in');
    });
  });

  // QA's round two: four defects that survived the first set of fixes. Each of
  // these is a distinct way for the tile and the hero to disagree, or for two
  // messages describing one movement to be counted as two.
  group('round two: the tile must never disagree with the hero', () {
    /// A store on its own file, so a test can build two independent worlds.
    Future<Store> fresh() async {
      final String dir = Directory.systemTemp.createTempSync('r2').path;
      final Store s = await Store.open(path: '$dir/db.sqlite');
      addTearDown(() async {
        await s.close();
        try {
          Directory(dir).deleteSync(recursive: true);
        } catch (_) {}
      });
      return s;
    }

    Future<void> bill(Store s, int at) => s.ingest(
          externalId: 'bill',
          sender: 'AD-ICICIB',
          body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000 '
              'due date 25-12-2026.',
          receivedAt: at,
          engine: engine,
        );

    test('one payment straddling midnight is not two', () async {
      // The bank's debit at 23:50, the issuer's confirmation at 00:10. Keying the
      // fold on the calendar day split this into two payments.
      final Store s = await fresh();
      final int t1 = DateTime(2026, 12, 10, 23, 50).millisecondsSinceEpoch;
      await bill(s, t1 - 86400000);
      await s.ingest(
        externalId: 'bank',
        sender: 'VM-ICICIB',
        body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
            'payment. Avl Bal INR 44,000.',
        receivedAt: t1,
        engine: engine,
      );
      await s.ingest(
        externalId: 'card',
        sender: 'AD-ICICIB',
        body: 'Payment of Rs 6,000.00 received on your ICICI Credit Card XX5005. '
            'Thank you.',
        receivedAt: t1 + 20 * 60000,
        engine: engine,
      );

      final Map<String, Object?> l = await s.ledgerSummary();
      expect((l['cash_net'] as num).toDouble(), -6000.0);
      expect((l['card_payments'] as num).toDouble(), 6000.0,
          reason: 'one movement across midnight is still one movement');
    });

    test('the breakdown respects the same window as the hero', () async {
      final Store s = await fresh();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await bill(s, now - 60 * 86400000);
      await s.ingest(
        externalId: 'old',
        sender: 'VM-ICICIB',
        body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
            'payment. Avl Bal INR 44,000.',
        receivedAt: now - 60 * 86400000,
        engine: engine,
      );
      await s.ingest(
        externalId: 'new',
        sender: 'VM-ICICIB',
        body: 'Rs 7,000.00 debited from A/c XX4321 towards ICICI Credit Card '
            'payment. Avl Bal INR 37,000.',
        receivedAt: now - 86400000,
        engine: engine,
      );

      final Map<String, Object?> win =
          await s.ledgerSummary(sinceMs: now - 30 * 86400000);
      expect((win['cash_net'] as num).toDouble(), -7000.0);
      expect((win['card_payments'] as num).toDouble(), 7000.0,
          reason: 'a 30-day hero must not sit above an all-time breakdown');
    });

    test('a credit that names no account still separates two payments', () async {
      // The salary wording an Indian bank uses most: no A/c printed, so the parsed
      // account is NULL. Requiring the credit to match the debit's account string
      // made the guard miss it and swallowed a real second payment.
      final Store s = await fresh();
      const int at = 1790000000000;
      await bill(s, at);
      for (final (String id, int day, String body) in <(String, int, String)>[
        ('p1', 0,
            'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card XX5005 '
                'payment. Avl Bal INR 44,000.'),
        ('salary', 1,
            'INR 6,000.00 credited to your account by NEFT on 11-Dec-26. '
                'Avl Bal INR 50,000.'),
        ('p2', 2,
            'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card XX5005 '
                'payment. Avl Bal INR 44,000.'),
      ]) {
        await s.ingest(
          externalId: id,
          sender: 'VM-ICICIB',
          body: body,
          receivedAt: at + day * 86400000,
          engine: engine,
        );
      }
      expect(await s.db.query('card_payments'), hasLength(2));
    });

    test('a card is not minted twice because of arrival order', () async {
      // A numberless "towards ICICI Credit Card payment" mints icici|null. When the
      // issuer's confirmation then names XX5005, the same card exists twice, the two
      // sides get different dedupe keys, and the answer depends on order.
      const String bank = 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit '
          'Card payment. Avl Bal INR 44,000.';
      const String card =
          'Payment of Rs 6,000.00 received on your ICICI Credit Card XX5005. Thank you.';
      const int at = 1790000000000;

      Future<(int, double, double)> run(bool bankFirst) async {
        final Store s = await fresh();
        // Deliberately NO bill first. With a bill present the card row already exists
        // with its tail, so `ensureCard` never has to guess and the defect stays
        // hidden — QA's shape is a fresh install receiving a numberless debit from a
        // bank the app has never seen a statement from.
        await s.ingest(
          externalId: bankFirst ? 'one' : 'two',
          sender: 'VM-ICICIB',
          body: bank,
          receivedAt: bankFirst ? at : at + 60000,
          engine: engine,
        );
        await s.ingest(
          externalId: bankFirst ? 'two' : 'one',
          sender: 'AD-ICICIB',
          body: card,
          receivedAt: bankFirst ? at + 60000 : at,
          engine: engine,
        );
        final Map<String, Object?> l = await s.ledgerSummary();
        return (
          (await s.cardCycles()).length,
          (l['cash_net'] as num).toDouble(),
          (l['card_payments'] as num).toDouble(),
        );
      }

      final (int cardsA, double heroA, double tileA) = await run(true);
      final (int cardsB, double heroB, double tileB) = await run(false);
      expect(cardsA, cardsB, reason: 'the same two SMS are the same one card');
      expect(heroA, heroB);
      expect(tileA, tileB);
      expect(tileA, 6000.0);
    });
  });
}
