/// Blocked senders: the list, the row wording, and the undo.
///
/// The defect this covers is not a wrong string — it is that a block was
/// permanent and silent. `blockThread` wrote `threads.blocked = 1`, and nothing
/// anywhere showed that it had happened or offered a way back, so the only way
/// to un-block a sender was to uninstall. The store half (`unblockThread`) was
/// fixed in Wave 2 and is tested against real SQLite in `store_test.dart`; what
/// is pinned here is that the screen exists, finds those rows, and that a tap
/// really does restore them.
library;

// ignore_for_file: deprecated_member_use
// Same suppression as the UI files: `package:flutter/material.dart` is
// deprecated in favour of a successor package newer than this app's dependency
// floor.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/format.dart';
import 'package:smsgrid/src/ui/senders_screen.dart';

int at(int year, int month, int day, [int hour = 12]) =>
    DateTime(year, month, day, hour).millisecondsSinceEpoch;

Map<String, Object?> blockedRow({
  int id = 1,
  String address = 'VM-SPAMMER',
  String? name,
  int blockedAt = 0,
  int messageCount = 3,
}) =>
    <String, Object?>{
      'id': id,
      'address': address,
      'name': name,
      'blocked': 1,
      'blocked_at': blockedAt,
      'message_count': messageCount,
    };

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  // ---------------------------------------------------------------------
  // Row wording — pure, so the pluralisation and the date cannot rot
  // ---------------------------------------------------------------------

  group('blockedSenderName', () {
    test('a contact name wins over the stored name and the address', () {
      expect(
        blockedSenderName(blockedRow(name: 'Stored'), contactName: 'Amma'),
        'Amma',
      );
    });

    test('falls back to the stored thread name, then the address', () {
      expect(blockedSenderName(blockedRow(name: 'Stored')), 'Stored');
      expect(blockedSenderName(blockedRow(address: 'VM-SPAMMER')), 'SPAMMER');
    });

    test('never renders a blank title', () {
      expect(blockedSenderName(blockedRow(address: '')), 'Unknown sender');
      expect(blockedSenderName(<String, Object?>{}), 'Unknown sender');
    });
  });

  group('blockedSenderCaption', () {
    final int now = at(2026, 12, 9);

    test('counts the messages that come back with the sender', () {
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 12, 8), messageCount: 1),
          nowMs: now,
        ),
        '1 message · blocked yesterday',
      );
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 12, 8), messageCount: 41),
          nowMs: now,
        ),
        '41 messages · blocked yesterday',
      );
    });

    test('says "blocked today" for a block made the same day', () {
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 12, 9, 7), messageCount: 3),
          nowMs: now,
        ),
        '3 messages · blocked today',
      );
    });

    test('says "blocked yesterday" for the day before', () {
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 12, 8, 22), messageCount: 2),
          nowMs: now,
        ),
        '2 messages · blocked yesterday',
      );
    });

    test('keeps "on" and the full date for anything older', () {
      // Past `dayLabel`'s seven-day window it falls back to a date, and a date
      // needs the preposition — "blocked on 20 November", not "blocked 20 November".
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 11, 20, 9), messageCount: 5),
          nowMs: now,
        ),
        '5 messages · blocked on 20 November',
      );
      // A weekday name is still a name, so it keeps "on" as well.
      expect(
        blockedSenderCaption(
          blockedRow(blockedAt: at(2026, 12, 5, 11), messageCount: 1),
          nowMs: now,
        ),
        '1 message · blocked on ${dayLabel(at(2026, 12, 5), nowMs: now)}',
      );
    });

    test('keeps the count when the block date is unknown', () {
      expect(
        blockedSenderCaption(blockedRow(blockedAt: 0, messageCount: 2), nowMs: now),
        '2 messages',
      );
    });
  });

  group('blockedWhenPhrase', () {
    test('only the two relative words drop the preposition and the capital', () {
      expect(blockedWhenPhrase('Today'), 'today');
      expect(blockedWhenPhrase('Yesterday'), 'yesterday');
      expect(blockedWhenPhrase('Saturday'), 'on Saturday');
      expect(blockedWhenPhrase('3 December'), 'on 3 December');
      expect(blockedWhenPhrase('3 December 2025'), 'on 3 December 2025');
    });
  });

  group('unblockedMessage', () {
    test('says how many messages came back, and no count when there are none', () {
      expect(unblockedMessage('Amma', 1), 'Amma unblocked · 1 message back');
      expect(unblockedMessage('Amma', 7), 'Amma unblocked · 7 messages back');
      expect(unblockedMessage('Amma', 0), 'Amma unblocked');
    });
  });

  // ---------------------------------------------------------------------
  // The screen, against a real store
  // ---------------------------------------------------------------------

  /// A store holding one blocked sender with [count] live messages, plus one
  /// ordinary sender who must never appear on this screen.
  Future<AppState> seedBlocked(int count) async {
    final Store store = await Store.open(path: inMemoryDatabasePath);
    addTearDown(store.close);
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final int base = DateTime.now().millisecondsSinceEpoch - 3600000;
    for (int i = 0; i < count; i++) {
      await store.ingest(
        externalId: 'blocked_$i',
        sender: 'VM-SPAMMER',
        body: 'Congrats! You won a prize. Reply YES.',
        receivedAt: base + i * 1000,
        read: true,
        engine: engine,
      );
    }
    await store.ingest(
      externalId: 'friend_0',
      sender: 'VM-HDFCBK',
      body: 'Rs 250.00 debited from A/c XX4321.',
      receivedAt: base,
      read: true,
      engine: engine,
    );
    final List<Map<String, Object?>> threads = await store.db.query('threads',
        columns: <String>['id', 'address'], where: 'address = ?', whereArgs: <Object?>['VM-SPAMMER']);
    await store.blockThread((threads.first['id']! as num).toInt());
    return AppState(store: store, engine: engine);
  }

  testWidgets('lists a blocked sender and restores them on Unblock',
      (WidgetTester tester) async {
    late AppState state;
    await tester.runAsync(() async {
      state = await seedBlocked(3);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: SendersScreen(state: state),
        ),
      ),
    );

    // The screen loads in initState. Real I/O never completes inside the
    // fake-async zone, so hand control back to the loop a fixed number of times
    // — never pumpAndSettle, which would wait on an animation forever.
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }

    // The blocked sender is on the list with their count, the ordinary sender
    // is not, and the undo is a visible button rather than a hidden gesture.
    expect(find.text('SPAMMER'), findsOneWidget);
    expect(find.textContaining('3 messages'), findsOneWidget);
    expect(find.text('Unblock'), findsOneWidget);
    expect(find.text('HDFCBK'), findsNothing);

    // Nothing has been restored yet — the list is the state, not a promise.
    final List<Map<String, Object?>> before =
        (await tester.runAsync(state.store.blockedThreads))!;
    expect(before, hasLength(1));

    await tester.tap(find.text('Unblock'));
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }

    // The row is gone, the store agrees, and the SnackBar says what came back.
    expect(find.text('SPAMMER'), findsNothing);
    expect(find.textContaining('unblocked'), findsOneWidget);

    final List<Map<String, Object?>> after =
        (await tester.runAsync(state.store.blockedThreads))!;
    expect(after, isEmpty, reason: 'the Unblock button did not reach the store');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('an empty list explains what a block does and that it is undoable',
      (WidgetTester tester) async {
    late AppState state;
    await tester.runAsync(() async {
      final Store store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: SendersScreen(state: state),
        ),
      ),
    );
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(find.text('Nothing blocked'), findsOneWidget);
    expect(find.textContaining('one tap brings them back'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
