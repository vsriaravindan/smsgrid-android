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
}
