/// Sender flags and archive reachability, at the level the owner sees them.
///
/// Archive used to be a one-way flag: `archiveThread` existed, set a column nothing
/// read, and the mailbox was unchanged — so "archive" did nothing at all. Now the
/// list query filters on it, the pill counts it, and every flag a sender carries is
/// listed with its own undo.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/senders_screen.dart';

late RulesEngine engine;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  group('flagsOf', () {
    test('lists every flag a sender carries, strongest first', () {
      expect(flagsOf(<String, Object?>{'blocked': 1, 'archived': 1, 'muted': 1}),
          <String>['blocked', 'archived', 'muted']);
      expect(flagsOf(<String, Object?>{'muted': 1}), <String>['muted']);
      expect(flagsOf(<String, Object?>{}), isEmpty);
      // A flag stored as anything but 1 is off, including null on an old row.
      expect(flagsOf(<String, Object?>{'blocked': 0, 'muted': null}), isEmpty);
    });
  });

  group('undoLabel', () {
    test('undoes each flag in the voice of the action', () {
      expect(undoLabel('blocked'), 'Unblock');
      expect(undoLabel('muted'), 'Unmute');
      expect(undoLabel('archived'), 'Unarchive');
    });
  });

  group('sendersSummary', () {
    test('names each count, and says so when there is nothing', () {
      expect(sendersSummary(0, 0, 0), 'Nobody is blocked, archived or muted.');
      expect(sendersSummary(1, 0, 0), contains('1 blocked'));
      expect(sendersSummary(2, 3, 0), allOf(contains('2 blocked'), contains('3 archived')));
      expect(sendersSummary(2, 3, 1), contains('1 muted'));
    });
  });

  group('flags in the store', () {
    test('archiving removes a sender from the list and keeps them reachable', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_flags');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/a.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      await s.ingest(
        externalId: 'sms_1',
        sender: 'AD-SHOP',
        body: 'Mega sale. Hurry, ends Sunday.',
        receivedAt: now - 3600000,
        engine: engine,
      );
      await s.ingest(
        externalId: 'sms_2',
        sender: 'VM-HDFCBK',
        body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
        receivedAt: now - 1800000,
        engine: engine,
      );

      final int shopId = ((await s.db.query('threads',
              where: 'address = ?', whereArgs: <Object?>['AD-SHOP']))
          .single['id']! as num)
          .toInt();

      expect(await s.messageCount(), 2);
      expect(await s.messageCount(archived: true), 0);

      await s.setThreadFlags(shopId, archived: true);

      expect(await s.messageCount(), 1, reason: 'the inbox no longer lists them');
      expect(await s.messageCount(archived: true), 1, reason: 'but they are not gone');
      expect((await s.messages()).length, 1);
      expect((await s.messages(archived: true)).single['sender'], 'AD-SHOP');

      // The archived sender is also no longer counted in the category pills the
      // inbox shows above that list, or the badge and the list disagree.
      final Map<String, int> counts = await s.countsByCategory();
      expect(counts.values.fold<int>(0, (int a, int b) => a + b), 1);

      await s.setThreadFlags(shopId, archived: false);
      expect(await s.messageCount(), 2);
      expect(await s.messageCount(archived: true), 0);
    });

    test('sendersWithFlags returns one row per sender, with its counts', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_flags2');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/b.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      for (int i = 0; i < 3; i++) {
        await s.ingest(
          externalId: 'sms_s$i',
          sender: 'VM-SPAM',
          body: 'You have won a prize. Claim now.',
          receivedAt: now - i * 60000,
          engine: engine,
        );
      }
      final int id = ((await s.db.query('threads',
              where: 'address = ?', whereArgs: <Object?>['VM-SPAM']))
          .single['id']! as num)
          .toInt();

      expect(await s.sendersWithFlags(), isEmpty, reason: 'nothing flagged yet');

      await s.blockThread(id);
      final List<Map<String, Object?>> rows = await s.sendersWithFlags();
      expect(rows, hasLength(1));
      expect(rows.single['blocked'], 1);
      expect(rows.single['message_count'], 3);
      expect(rows.single['address'], 'VM-SPAM');
    });

    test('a sender who is both muted and archived appears once with both flags', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_flags3');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/c.db');
      addTearDown(s.close);

      await s.ingest(
        externalId: 'sms_x',
        sender: 'AD-OFFER',
        body: 'A message from a shop.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: engine,
      );
      final int id = ((await s.db.query('threads',
              where: 'address = ?', whereArgs: <Object?>['AD-OFFER']))
          .single['id']! as num)
          .toInt();

      await s.setThreadFlags(id, muted: true);
      await s.setThreadFlags(id, archived: true);

      final List<Map<String, Object?>> rows = await s.sendersWithFlags();
      expect(rows, hasLength(1), reason: 'one row, both flags — not two rows');
      expect(flagsOf(rows.single), <String>['archived', 'muted']);
    });
  });
}
