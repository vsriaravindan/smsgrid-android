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
  FakeSmsBridge(this.inbox, {List<DeviceSms>? outbox})
      : outbox = outbox ?? <DeviceSms>[];

  List<DeviceSms> inbox;

  /// The sent folder. Separate ids from [inbox] on purpose: a device `_id` is
  /// only unique within its own provider, so both folders can hold row 42.
  List<DeviceSms> outbox;

  int? lastSince;
  int? lastLimit;
  int reads = 0;
  int outboxReads = 0;

  /// Set to make the platform read throw, standing in for a provider that
  /// refuses the cursor mid-sweep.
  bool failReads = false;

  /// Set to make only the sent-folder read throw.
  bool failOutbox = false;

  @override
  Future<List<DeviceSms>> readInbox({
    int limit = 2000,
    int? since,
    int? beforeDate,
    String? beforeId,
  }) async {
    if (failReads) throw StateError('provider refused the cursor');
    reads++;
    lastSince = since;
    lastLimit = limit;
    return _page(inbox, limit: limit, since: since, beforeDate: beforeDate, beforeId: beforeId);
  }

  @override
  Future<List<DeviceSms>> readOutbox({
    int limit = 500,
    int? since,
    int? beforeDate,
    String? beforeId,
  }) async {
    if (failOutbox) throw StateError('provider refused the sent folder');
    outboxReads++;
    return _page(outbox, limit: limit, since: since, beforeDate: beforeDate, beforeId: beforeId);
  }

  /// Mirrors MainActivity.readMessages: date DESC, _id DESC, keyset cursor on
  /// (date, _id). A fake that ignored the cursor would hide a paging bug.
  static List<DeviceSms> _page(
    List<DeviceSms> all, {
    required int limit,
    int? since,
    int? beforeDate,
    String? beforeId,
  }) {
    final int? before = beforeId == null ? null : int.tryParse(beforeId);
    final List<DeviceSms> filtered = all.where((DeviceSms m) {
      if (since != null && m.date <= since) return false;
      if (beforeDate != null) {
        if (before == null) {
          if (m.date >= beforeDate) return false;
        } else {
          final int id = int.tryParse(m.id) ?? 0;
          if (!(m.date < beforeDate || (m.date == beforeDate && id < before))) {
            return false;
          }
        }
      }
      return true;
    }).toList()
      ..sort((DeviceSms a, DeviceSms b) {
        final int byDate = b.date.compareTo(a.date);
        if (byDate != 0) return byDate;
        return (int.tryParse(b.id) ?? 0).compareTo(int.tryParse(a.id) ?? 0);
      });
    return filtered.take(limit).toList();
  }

  @override
  Future<List<DeviceSms>> drainPending() async => const <DeviceSms>[];

  @override
  Future<int> countInbox() async => inbox.length;
}

const int kDay = 86400000;
const int kHour = 3600000;

DeviceSms sms(String id, String body, int at, {bool read = false}) =>
    DeviceSms(id: id, address: 'VM-HDFCBK', body: body, date: at, read: read);

/// A message from the phone's sent folder. The id is deliberately in the same
/// numeric space as [sms]: inbox row 42 and sent row 42 are different messages,
/// and the sweep must be able to store both.
DeviceSms sent(String id, String body, int at, {String to = '+91 98111 22233'}) =>
    DeviceSms(id: id, address: to, body: body, date: at, read: true);

void main() {
  late RulesEngine engine;
  final int now = DateTime.now().millisecondsSinceEpoch;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  int dbCounter = 0;

  Future<(AppState, Store, FakeSmsBridge)> boot(List<DeviceSms> inbox,
      {List<DeviceSms> outbox = const <DeviceSms>[]}) async {
    // A unique path per boot: sqflite caches open databases by path, so two live
    // ':memory:' handles would resolve to the same database.
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_sync_${dbCounter++}');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/smsgrid.db');
    final FakeSmsBridge bridge = FakeSmsBridge(inbox, outbox: <DeviceSms>[...outbox]);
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

  group('paged full sweep', () {
    test('a mailbox larger than one page is fully swept and the sweep is stamped', () async {
      // The owner's inbox exceeds the old single-read cap. Back then
      // `length < limit` could never be true, so `last_full_sweep` was never
      // written and the full sweep ran on EVERY launch and resume — reading and
      // re-checking thousands of messages each time. The sweep must finish and
      // record itself, or the 24-hour throttle never starts.
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 0; i < 7; i++) sms('${i + 1}', 'Message ${i + 1}', now - i * kDay - kHour),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);

      await state.syncInbox(full: true, pageSize: 3);

      expect(await store.messageCount(), 7, reason: 'every page is read');
      expect(state.lastRemoved, 0);
      expect(bridge.reads, greaterThanOrEqualTo(3), reason: 'the inbox was read page by page');
      expect(await store.getSetting('last_full_sweep'), isNotNull,
          reason: 'a completed full sweep starts the 24-hour throttle');
    });

    test('after a paged full sweep the next sweep is incremental, not another full read', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 0; i < 5; i++) sms('${i + 1}', 'Old ${i + 1}', now - i * kDay - kHour),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox(full: true, pageSize: 2);
      expect(await store.messageCount(), 5);

      inbox.add(sms('99', 'Brand new message', now + 1000));
      bridge.lastSince = null;
      bridge.reads = 0;

      await state.syncInbox();

      expect(await store.messageCount(), 6);
      expect(bridge.lastSince, isNotNull,
          reason: 'the incremental window is used once the sweep is stamped');
      expect(bridge.lastSince!, greaterThanOrEqualTo(now - 2 * kDay),
          reason: 'the window starts at the newest stored message, not the epoch');
      expect(bridge.reads, 1, reason: 'one small page, not the whole inbox again');
    });

    test('messages sharing a timestamp survive a page boundary', () async {
      final int at = now - kDay;
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 1; i <= 5; i++) sms('$i', 'Same second $i', at),
      ];
      final (AppState state, Store store, _) = await boot(inbox);

      await state.syncInbox(full: true, pageSize: 2);

      expect(await store.messageCount(), 5,
          reason: 'date-only paging would drop rows across the boundary');
    });

    test('a launch sync with allowFull false stays incremental; the full sweep waits', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 1; i <= 5; i++) sms('$i', 'Message $i', now - i * kDay),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox(full: true, pageSize: 2);
      expect(await store.messageCount(), 5);

      // The 24-hour sweep is due again, and one new SMS arrives.
      await store.setSetting('last_full_sweep', '0');
      inbox.add(sms('42', 'Fresh message', now + 5000));
      bridge.reads = 0;
      bridge.lastSince = null;

      await state.syncInbox(allowFull: false);

      expect(await store.messageCount(), 6);
      expect(bridge.reads, 1,
          reason: 'only the incremental page is read, not the whole inbox');
      expect(bridge.lastSince, isNotNull);
      expect(await store.getSetting('last_full_sweep'), '0',
          reason: 'the incremental pass must not pretend the full sweep ran');
      state.dispose();
    });

    test('a full sweep is capped to the newest window and still starts its throttle', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 0; i < 9; i++) sms('${i + 1}', 'Message ${i + 1}', now - i * kDay - kHour),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);

      await state.syncInbox(full: true, limit: 5, pageSize: 2);

      final List<Map<String, Object?>> rows = await store.messages(limit: 20);
      expect(rows, hasLength(5), reason: 'only the newest window is imported');
      expect(rows.map((Map<String, Object?> r) => r['external_id']).toSet(),
          <String>{'sms_1', 'sms_2', 'sms_3', 'sms_4', 'sms_5'});
      expect(state.lastRemoved, 0,
          reason: 'a windowed read must never reconcile messages older than the window');
      expect(await store.getSetting('last_full_sweep'), isNotNull,
          reason: 'a sweep that read its window has done its job and starts the 24h throttle');

      // The next sweep is incremental, not another full read of the inbox.
      bridge.reads = 0;
      bridge.lastSince = null;
      await state.syncInbox();
      expect(bridge.reads, 1);
      expect(bridge.lastSince, isNotNull);
    });

    test('deleted messages are still reconciled after a paged sweep', () async {
      final List<DeviceSms> inbox = <DeviceSms>[
        for (int i = 1; i <= 5; i++) sms('$i', 'Message $i', now - i * kDay),
      ];
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(inbox);
      await state.syncInbox(full: true, pageSize: 2);
      expect(await store.messageCount(), 5);

      bridge.inbox.removeWhere((DeviceSms m) => m.id == '3');
      await state.syncInbox(full: true, pageSize: 2);

      expect(await store.messageCount(), 4);
      expect(state.lastRemoved, 1);
    });
  });

  group('outbound messages', () {
    test('an outbound row ingests as direction out and is visible', () async {
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(
        <DeviceSms>[sms('42', 'Hello from the bank', now - 2 * kDay)],
        outbox: <DeviceSms>[sent('42', 'Thanks, paid it yesterday', now - kDay)],
      );

      await state.syncInbox();

      expect(bridge.outboxReads, 1, reason: 'the sweep asks the sent folder too');
      final List<Map<String, Object?>> rows = await store.messages();
      expect(rows, hasLength(2));

      final Map<String, Object?> outbound = rows.firstWhere(
        (Map<String, Object?> r) => r['body'] == 'Thanks, paid it yesterday',
      );
      expect(outbound['direction'], 'out');
      expect(outbound['external_id'], 'sent_42');
      expect(outbound['read'], 1, reason: 'the owner wrote it, so it is never unread');

      final Map<String, Object?> inbound = rows.firstWhere(
        (Map<String, Object?> r) => r['body'] == 'Hello from the bank',
      );
      // The schema default is 'in', which is exactly how this silently goes
      // wrong: an unset direction would look correct here. The sweep states it.
      expect(inbound['direction'], 'in');
      expect(inbound['external_id'], 'sms_42');
      expect(await store.unreadCount(), 1, reason: 'only the inbound row is unread');
    });

    test('the same device id in both folders stores two messages, not one', () async {
      // A device `_id` is unique only within its own provider folder. Row 42 of
      // the inbox and row 42 of the sent folder are different messages, so a
      // shared prefix would have one overwrite the other on the unique index.
      final (AppState state, Store store, _) = await boot(
        <DeviceSms>[sms('42', 'Inbound row forty-two', now - kDay)],
        outbox: <DeviceSms>[sent('42', 'Outbound row forty-two', now - 2000)],
      );

      await state.syncInbox();

      expect(await store.messageCount(), 2);
      final List<Map<String, Object?>> rows = await store.messages();
      expect(
        rows.map((Map<String, Object?> r) => r['external_id']).toSet(),
        <String>{'sms_42', 'sent_42'},
      );
    });

    test('a full sweep that sees no outbound row deletes no outbound row', () async {
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(
        <DeviceSms>[sms('1', 'Still on the phone', now - kDay)],
        outbox: <DeviceSms>[sent('7', 'Sent from the phone', now - 2 * kDay)],
      );
      await state.syncInbox();

      // The reconcile is built from an inbox-only set: no `sent_` id in it at all.
      // That is the whole point — an inbox read can never speak for the sent
      // folder, so it must not be able to retire an outbound row.
      await state.syncInbox(full: true);
      expect(state.lastRemoved, 0);

      final int deleted = await _deletedFlag(store, 'sent_7');
      expect(deleted, 0, reason: 'the outbound row is untouched by an inbox reconcile');

      // Again with the sent folder empty, which is the shape of a real failure:
      // the outbound row is now genuinely absent from the device read.
      bridge.outbox.clear();
      await state.syncInbox(full: true);
      expect(await _deletedFlag(store, 'sent_7'), 0);
      expect(await store.messageCount(), 2);
    });

    test('an inbound row genuinely gone from the device is still retired', () async {
      // The guard must not have switched reconcile off. If it had, a message the
      // owner deleted on their phone would sit in the app forever.
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(
        <DeviceSms>[
          sms('1', 'Keep me', now - kDay),
          sms('2', 'Delete me on the phone', now - 2 * kDay),
        ],
        outbox: <DeviceSms>[sent('9', 'A sent message', now - 3 * kDay)],
      );
      await state.syncInbox();

      bridge.inbox.removeWhere((DeviceSms m) => m.id == '2');
      await state.syncInbox(full: true);

      expect(state.lastRemoved, 1);
      expect(await _deletedFlag(store, 'sms_2'), 1, reason: 'gone from the inbox');
      expect(await _deletedFlag(store, 'sms_1'), 0);
      expect(await _deletedFlag(store, 'sent_9'), 0);
    });

    test('the same platform id ingested twice does not duplicate, both prefixes', () async {
      final (AppState state, Store store, _) = await boot(
        <DeviceSms>[sms('5', 'Inbound once', now - kDay)],
        outbox: <DeviceSms>[sent('5', 'Outbound once', now - 2000)],
      );

      await state.syncInbox();
      expect(await store.messageCount(), 2);

      // A second full sweep re-reads both rows, the way the one-minute overlap
      // and the periodic full sweep both do.
      await state.syncInbox(full: true);
      await state.syncInbox(full: true);

      expect(await store.messageCount(), 2, reason: 'keyed on the prefixed id');
      final List<Map<String, Object?>> rows = await store.messages();
      expect(
        rows.where((Map<String, Object?> r) => r['external_id'] == 'sms_5'),
        hasLength(1),
      );
      expect(
        rows.where((Map<String, Object?> r) => r['external_id'] == 'sent_5'),
        hasLength(1),
      );
    });

    test('a refused sent folder does not cost the inbox rows', () async {
      final (AppState state, Store store, FakeSmsBridge bridge) = await boot(
        <DeviceSms>[sms('3', 'Inbound survives', now - kDay)],
      );
      bridge.failOutbox = true;

      await state.syncInbox();

      expect(state.phase, AppPhase.ready);
      expect(await store.messageCount(), 1);
    });

    test('an inbox read failure still fails the sync loudly', () async {
      // The outbox guard must not have turned every provider failure into a
      // silent empty sweep.
      final (AppState state, Store _, FakeSmsBridge bridge) = await boot(<DeviceSms>[]);
      bridge.failReads = true;

      await state.syncInbox();

      expect(state.lastError, contains('provider refused the cursor'));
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

/// The raw `deleted` flag for one row.
///
/// [Store.messageCount] only counts live rows, so it cannot tell "the row is gone
/// from the device and retired" from "the row was never there". Reading the flag
/// itself is the only way to prove reconcile did or did not touch a row.
Future<int> _deletedFlag(Store store, String externalId) async {
  final List<Map<String, Object?>> rows = await store.db.query(
    'messages',
    columns: <String>['deleted'],
    where: 'external_id = ?',
    whereArgs: <Object?>[externalId],
  );
  expect(rows, hasLength(1), reason: 'row $externalId must still exist');
  return ((rows.single['deleted'] as num?) ?? 0).toInt();
}
