import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

Future<Store> openStore(String path) async {
  final Store s = await Store.open(path: path);
  return s;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  test('export then restore into a fresh store reproduces every table', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_rt');
    addTearDown(() => dir.delete(recursive: true));

    final Store a = await openStore('${dir.path}/a.db');
    final int now = DateTime.now().millisecondsSinceEpoch;

    await a.ingest(
      externalId: 'sms_1',
      sender: 'VM-HDFCBK',
      body: 'Rs 2,499.00 debited from A/c XX4321 at AMAZON. Avl Bal INR 42,000.',
      receivedAt: now - 86400000,
      engine: engine,
    );
    await a.ingest(
      externalId: 'sms_2',
      sender: 'VM-ICICIB',
      body: 'Rs 6,000.00 debited from A/c XX4321 towards credit card payment. Avl Bal INR 36,000.',
      receivedAt: now - 3600000,
      engine: engine,
    );
    await a.ingest(
      externalId: 'sms_3',
      sender: 'VM-OTP',
      body: 'Your HDFC net banking OTP is 482913. Valid for 10 minutes. Do not share.',
      receivedAt: now - 60000,
      engine: engine,
      read: true,
    );

    final Map<String, Object?> payload = await a.exportPayload(appVersion: '1.7.0');

    final Map<String, int> countsA = <String, int>{
      for (final String t in Store.kBackupTables)
        t: (await a.db.query(t)).length,
    };
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');
    await b.restorePayload(payload);

    final Map<String, int> countsB = <String, int>{
      for (final String t in Store.kBackupTables)
        t: (await b.db.query(t)).length,
    };

    for (final String t in Store.kBackupTables) {
      expect(countsB[t], countsA[t], reason: 'table $t should have the same row count');
    }

    // The restored messages must be visible and must not look unread/unhidden.
    final List<Map<String, Object?>> restored = await b.messages();
    expect(restored.length, 3);
    expect(restored.map((Map<String, Object?> r) => r['external_id']).every(
        (Object? id) => '$id'.startsWith('restored_')), isTrue);

    // Second restore is a no-op.
    final Map<String, int> again = await b.restorePayload(payload);
    expect(again['messages'], 0, reason: 'a second restore must insert nothing');
    for (final String t in <String>['codes', 'transactions', 'reminders', 'deliveries']) {
      expect(again[t], 0, reason: '$t must not double on a second restore');
    }
    await b.close();
  });

  test('a restore survives a reconcile sweep', () async {
    // This is the trap: reconcile marks every sms_ row a full sweep did not see as
    // deleted. A restore that kept original external ids would be erased by the
    // next sweep.
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_rc');
    addTearDown(() => dir.delete(recursive: true));
    final int now = DateTime.now().millisecondsSinceEpoch;

    final Store a = await openStore('${dir.path}/a.db');
    await a.ingest(
      externalId: 'sms_9',
      sender: 'VM-HDFCBK',
      body: 'Rs 900.00 debited from A/c XX4321 at CAFE. Avl Bal INR 41,100.',
      receivedAt: now - 86400000,
      engine: engine,
    );
    final Map<String, Object?> payload = await a.exportPayload();
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');
    await b.restorePayload(payload);

    // A full sweep of a phone that does not have these SMS at all.
    final int removed = await b.reconcileDeviceMessages(<String>{'sms_777'});
    expect(removed, 0, reason: 'a restored row is not an sms_ row any more');
    expect((await b.messages()).length, 1, reason: 'the restored message survives');
    await b.close();
  });

  test('a child whose message is missing is dropped, not attached to a stranger', () async {
    final Map<String, Object?> payload = <String, Object?>{
      'tables': <String, Object?>{
        'messages': <Map<String, Object?>>[],
        'transactions': <Map<String, Object?>>[
          <String, Object?>{
            'id': 5,
            'message_id': 999,
            'direction': 'debit',
            'amount': 100.0,
          },
        ],
      },
    };
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_orph');
    addTearDown(() => dir.delete(recursive: true));
    final Store s = await openStore('${dir.path}/c.db');
    final Map<String, int> inserted = await s.restorePayload(payload);
    expect(inserted['transactions'], 0);
    expect((await s.db.query('transactions')).length, 0);
    await s.close();
  });

  test('previewRestore counts what would actually be added', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_pv');
    addTearDown(() => dir.delete(recursive: true));
    final int now = DateTime.now().millisecondsSinceEpoch;

    final Store a = await openStore('${dir.path}/a.db');
    for (int i = 0; i < 3; i++) {
      await a.ingest(
        externalId: 'sms_$i',
        sender: 'VM-TEST',
        body: 'Rs ${100 + i}.00 debited from A/c XX4321 at SHOP$i. Avl Bal INR 1,000.',
        receivedAt: now - (i + 1) * 3600000,
        engine: engine,
      );
    }
    final Map<String, Object?> payload = await a.exportPayload();
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');
    expect(await b.previewRestore(payload), 3);
    await b.restorePayload(payload);
    expect(await b.previewRestore(payload), 0, reason: 'nothing left to add');
    await b.close();
  });

  test('archived senders leave the inbox and are found under archived', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_ar');
    addTearDown(() => dir.delete(recursive: true));
    final int now = DateTime.now().millisecondsSinceEpoch;

    final Store s = await openStore('${dir.path}/a.db');
    await s.ingest(
      externalId: 'sms_a',
      sender: 'AD-PROMO',
      body: 'Big sale this weekend only. Shop now.',
      receivedAt: now - 3600000,
      engine: engine,
    );
    await s.ingest(
      externalId: 'sms_b',
      sender: 'VM-HDFCBK',
      body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
      receivedAt: now - 1800000,
      engine: engine,
    );
    final List<Map<String, Object?>> threads =
        await s.db.query('threads', where: 'address = ?', whereArgs: <Object?>['AD-PROMO']);
    final int id = (threads.single['id']! as num).toInt();

    expect(await s.messageCount(), 2);

    await s.setThreadFlags(id, archived: true);
    expect(await s.messageCount(), 1);
    expect((await s.messages()).length, 1);
    expect(await s.messageCount(archived: true), 1);
    expect((await s.messages(archived: true)).length, 1);

    // Un-archive brings it back.
    await s.setThreadFlags(id, archived: false);
    expect(await s.messageCount(), 2);

    // setThreadFlags must not touch a flag it was not given.
    await s.muteThread(id);
    await s.setThreadFlags(id, archived: true);
    final Map<String, Object?> row =
        (await s.db.query('threads', where: 'id = ?', whereArgs: <Object?>[id])).single;
    expect(row['muted'], 1, reason: 'archiving must not unmute');
    expect(row['archived'], 1);
    await s.close();
  });
}
