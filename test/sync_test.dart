/// Sync behaviour: what gets imported, what gets reconciled, and what must not
/// be allowed to poison the incremental window.
///
/// These use a fake platform bridge, so the whole sweep — watermark, batching,
/// reconciliation — runs against real SQLite without a device.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';

/// A stand-in for `MainActivity`'s ContentResolver read.
class FakeSmsBridge extends SmsBridge {
  FakeSmsBridge(this.inbox);

  List<DeviceSms> inbox;
  int? lastSince;
  int? lastLimit;
  int reads = 0;

  /// Set to make the platform read throw, standing in for a provider that
  /// refuses the cursor mid-sweep.
  bool failReads = false;

  @override
  Future<List<DeviceSms>> readInbox({int limit = 2000, int? since}) async {
    if (failReads) throw StateError('provider refused the cursor');
    reads++;
    lastSince = since;
    lastLimit = limit;
    final List<DeviceSms> filtered = since == null
        ? <DeviceSms>[...inbox]
        : inbox.where((DeviceSms m) => m.date > since).toList();
    filtered.sort((DeviceSms a, DeviceSms b) => b.date.compareTo(a.date));
    return filtered.take(limit).toList();
  }

  @override
  Future<List<DeviceSms>> drainPending() async => const <DeviceSms>[];

  @override
  Future<int> countInbox() async => inbox.length;
}

const int kDay = 86400000;

DeviceSms sms(String id, String body, int at, {bool read = false}) =>
    DeviceSms(id: id, address: 'VM-HDFCBK', body: body, date: at, read: read);

void main() {
  late RulesEngine engine;
  final int now = DateTime.now().millisecondsSinceEpoch;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  int dbCounter = 0;

  Future<(AppState, Store, FakeSmsBridge)> boot(List<DeviceSms> inbox) async {
    // A unique path per boot: sqflite caches open databases by path, so two live
    // ':memory:' handles would resolve to the same database.
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_sync_${dbCounter++}');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/smsgrid.db');
    final FakeSmsBridge bridge = FakeSmsBridge(inbox);
    final AppState state = AppState(store: store, bridge: bridge, engine: engine);
    state.phase = AppPhase.ready;
    addTearDown(() async {
      state.stopWatching();
      await store.close();
    });
    return (state, store, bridge);
  }

  group('incremental window', () {
    test('demo rows do not advance the device watermark', () async {
      // A real message older than a demo row dated in the future. With the old
      // MAX(received_at) over every row, the window began after the demo data and
      // this message would never have imported.
      final List<DeviceSms> inbox = <DeviceSms>[
        sms('1', 'Rs 100 debited from A/c XX11. Avl Bal INR 500.', now - 5 * kDay),
      ];
      final (AppState state, Store store, _) = await boot(inbox);

      await store.ingest(
        externalId: 'demo_future',
        sender: 'VM-HDFCBK',
        body: 'Demo message from the future',
        receivedAt: now + 30 * kDay,
        engine: engine,
      );
      expect(await store.deviceHighWaterMark(), isNull,
          reason: 'no device message has been read yet');

      await state.syncInbox();

      expect(state.lastImported, 1, reason: 'the real message still imports');
      expect(await store.messageCount(), 2, reason: 'demo row plus the real one');
    });

    test('the second sweep only asks for what is new, with overlap', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        sms('1', 'First message', now - kDay),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox();
      expect(bridge.lastSince, isNull, reason: 'first sweep reads everything');

      await state.syncInbox();
      expect(bridge.lastSince, isNotNull);
      expect(bridge.lastSince, lessThanOrEqualTo(now - kDay),
          reason: 'overlap means the window starts at or before the newest row');
      expect(await store.messageCount(), 1);
    });

    test('a message that arrives later is ingested once', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        sms('1', 'First message', now - kDay),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox();

      bridge.inbox.add(sms('2', 'Second message', now - 1000));
      await state.syncInbox();
      expect(await store.messageCount(), 2);

      await state.syncInbox();
      expect(await store.messageCount(), 2, reason: 'idempotent on the platform id');
    });

    test('the device read flag is preserved', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        sms('1', 'Already read on the phone', now - kDay, read: true),
        sms('2', 'Unread on the phone', now - 2000),
      ];
      final (AppState state, Store store, _) = await boot(inbox);
      await state.syncInbox();
      expect(await store.unreadCount(), 1);
    });
  });

  group('reconciliation', () {
    test('messages deleted on the device are retired locally', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        sms('1', 'Keep me', now - kDay),
        sms('2', 'Delete me on the phone', now - 2 * kDay),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox();
      expect(await store.messageCount(), 2);

      bridge.inbox.removeWhere((DeviceSms m) => m.id == '2');
      await state.syncInbox(full: true);

      expect(await store.messageCount(), 1);
      expect(state.lastRemoved, 1);
    });

    test('demo rows survive a reconcile', () async {
      final List<DeviceSms> inbox = <DeviceSms>[sms('1', 'Real message', now - kDay)];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await store.ingest(
        externalId: 'demo_a',
        sender: 'AD-SHOP',
        body: 'Demo promotion',
        receivedAt: now - 3 * kDay,
        engine: engine,
      );
      await state.syncInbox(full: true);
      expect(await store.messageCount(), 2, reason: 'demo data is not the device inbox');

      bridge.inbox.clear();
      await state.syncInbox(full: true);
      expect(await store.messageCount(), 1, reason: 'only the device row goes away');
    });

    test('a truncated read never reconciles', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 0; i < 5; i++) sms('$i', 'Message $i', now - i * kDay),
      ];
      final (AppState state, Store store, _) = await boot(inbox);
      await state.syncInbox();

      // A limit smaller than the inbox means the page is partial; treating it as
      // the whole truth would retire every message that did not fit.
      await state.syncInbox(full: true, limit: 2);
      expect(await store.messageCount(), 5);
      expect(state.lastRemoved, 0);
    });
  });

  group('batching', () {
    test('ingestMany writes a batch and reports only new rows', () async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_batch');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/smsgrid.db');
      addTearDown(store.close);

      final List<SmsRecord> batch = <SmsRecord>[
        for (int i = 0; i < 250; i++)
          SmsRecord(
            externalId: 'batch_$i',
            sender: 'VM-HDFCBK',
            body: 'Batch message $i',
            receivedAt: now - i * 1000,
          ),
      ];
      expect(await store.ingestMany(batch, engine: engine), 250);
      expect(await store.messageCount(), 250);
      expect(await store.ingestMany(batch, engine: engine), 0,
          reason: 'the same batch twice writes nothing');
      expect(await store.messageCount(), 250);
    });
  });

  group('failure handling', () {
    test('a sync failure is recoverable, not a dead app', () async {
      final (AppState state, Store _, FakeSmsBridge bridge) = await boot(<DeviceSms>[]);
      bridge.failReads = true;

      await state.syncInbox();

      expect(state.phase, AppPhase.ready, reason: 'the app keeps working');
      expect(state.lastError, contains('provider refused'));
    });
  });
}
