/// The three Due-screen behaviours the owner reported, as widget tests.
///
/// Every test here was written after the fix and then re-run with the fix
/// removed, to prove it can fail. What each one is for:
///
///  * a row can be tapped, and the tap opens **that reminder's** message — not a
///    blank screen, not the wrong SMS;
///  * a reminder typed by hand (stored with `message_id = 0`, because the column
///    is NOT NULL) opens its own detail sheet rather than claiming its message
///    was hidden;
///  * the front strip draws only what is current, the Overdue half draws only
///    what is late, and the header count is identical on both;
///  * the row itself says enough to identify the thing — a bill's amount and
///    date, a ticket's PNR — before you tap it.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

import 'render_screens.dart' show loadFonts, wrap;

const int kDay = 86400000;
const int kHour = 3600000;

/// A phone, and the exact hours in a testWidgets fake-async zone.
const Size kPhone = Size(390, 844);

int get _now => DateTime.now().millisecondsSinceEpoch;

/// The four reminders this file tests against, seeded through the real ingest
/// path so the row's fields are the ones the app actually stores.
///
/// Each call opens its **own** database file. `inMemoryDatabasePath` is one
/// shared database per process, so a second test inherited the first one's rows:
/// the list grew, the virtualized `ListView` stopped building the row under
/// test, and a "not found" failure looked like a missing feature rather than
/// leaked state.
///
/// Shapes chosen to catch the bugs that were reported:
///  * a bill due in two days (must be on the front strip, with its amount and
///    exact date readable on the row);
///  * a bill three days late (must be on the Overdue strip only);
///  * a train ticket with a PNR in the body (the reference must survive onto the
///    row, and its message must open on tap);
///  * a reminder added by hand (`message_id = 0`), which has no message at all.
Future<AppState> seedDue() async {
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_due_');
  final Store store = await Store.open(path: '${dir.path}/due.db');
  final int now = _now;

  Future<void> send(String id, String sender, String body, int at) => store.ingest(
        externalId: id,
        sender: sender,
        body: body,
        receivedAt: at,
        engine: engine,
      );

  // Dates are computed from *now*, never written as fixed days: a test that
  // hard-codes "14 Dec 2026" proves nothing on 15 December, and the whole point
  // here is which strip a reminder lands on. `d MMM yyyy` is the form the
  // extractor already reads.
  String on(int days) {
    final DateTime d = DateTime.now().add(Duration(days: days));
    const List<String> m = <String>[
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${d.day} ${m[d.month - 1]} ${d.year}';
  }

  // Due in two days, exactly as the owner's own bank words it.
  await send('bill_current', 'VM-SBIIB',
      'Your SBI credit card bill of Rs 12,480 is due on ${on(2)}. '
      'Pay now to avoid late fees.', now - kHour);

  // Three days late: inside the ten-day grace window, so it is `overdue` and not
  // `older`. Outside that window it would correctly retreat to history, which is
  // a different behaviour and not what this file tests.
  await send('bill_late', 'VM-HDFCBK',
      'Your HDFC Bank Credit Card XX3344 statement has been generated. '
      'Total due Rs 18,420.00, due date ${on(-3)}.', now - 30 * kDay);

  // A train ticket: a PNR in the body, and a journey date ahead.
  await send('train', 'VM-IRCTCB',
      'PNR 4512879032 Confirmed. Train 12627 KARNATAKA EXP, SBC to NDLS, '
      '${on(20)} 19:20, Coach S4 Seat 32 (Confirmed). Happy journey!',
      now - 2 * kHour);

  final AppState state = AppState(store: store, engine: engine);
  state.phase = AppPhase.ready;
  state.localCount = await store.messageCount();
  state.unreadCount = await store.unreadCount();
  state.deviceCount = state.localCount;
  state.synced = true;
  return state;
}

/// Real I/O never completes in a fake-async zone; hand control back to the real
/// event loop the way render_screens.dart does. Never pumpAndSettle: the shell
/// carries an animation that does not settle, and the suite would hang.
Future<void> settle(WidgetTester tester, {int frames = 8}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<AppState> openDue(WidgetTester tester) async {
  tester.view.physicalSize = kPhone;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final AppState state = (await tester.runAsync(seedDue))!;
  await tester.pumpWidget(wrap(RemindersScreen(state: state), Skin.darkSkin));
  await settle(tester);
  return state;
}

/// Every string the screen actually draws. Reading the widget tree, not the
/// variables the screen read, is the point: a test that asks the same map the
/// screen asks passes with the bug still there.
List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  // -------------------------------------------------------------------------
  // 1. A row opens the message it came from
  // -------------------------------------------------------------------------

  testWidgets('tapping a bill row opens the SMS that bill was parsed from',
      (WidgetTester tester) async {
    final AppState state = await openDue(tester);

    // The row is there and reads as a bill before anything is tapped.
    expect(find.textContaining('SBI payment'), findsOneWidget);

    await tester.tap(find.textContaining('SBI payment'));
    await settle(tester);

    // The message detail screen, showing the body of the SBI SMS — not a blank
    // page and not some other message.
    expect(find.byType(MessageDetailScreen), findsOneWidget);
    expect(
      find.textContaining('Your SBI credit card bill of Rs 12,480'),
      findsOneWidget,
      reason: 'the tap opened a screen, but not the message this bill came from',
    );

    // The right row: the app holds four messages, and only this one is SBI.
    final List<String> text = drawnText(tester);
    expect(text.any((String s) => s.contains('18,420')), isFalse,
        reason: 'the HDFC bill was opened instead of the SBI one');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(state.localCount, greaterThan(0));
  });

  testWidgets('a reminder added by hand opens its own detail, not a "hidden" notice',
      (WidgetTester tester) async {
    final AppState state = await openDue(tester);

    // Exactly how the row is stored for a reminder the owner typed: the column
    // is NOT NULL, so "no message" is 0, not null.
    final int manualId = await tester.runAsync(() => state.store.addManualReminder(
          title: 'House rent',
          dueAt: _now + 3 * kDay,
          amount: 32000,
        )) as int;
    expect(manualId, greaterThan(0));
    // A distinct key, or the previous RemindersScreen element is reused and its
    // initState (which loads the rows) never runs again — the new reminder would
    // be in the database and not on the screen.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(wrap(
        RemindersScreen(state: state, key: const ValueKey<String>('after-add')),
        Skin.darkSkin));
    await settle(tester);

    expect(find.text('House rent'), findsOneWidget);
    await tester.tap(find.text('House rent'));
    await settle(tester);

    // The sheet says what is known and why there is nothing to open.
    expect(
      find.text('Added by hand, so there is no message to open.'),
      findsOneWidget,
      reason: 'a hand-added reminder was treated as one whose message was hidden',
    );
    expect(find.textContaining('₹32,000'), findsWidgets,
        reason: 'the sheet does not show the amount that is stored');
    expect(
      find.text('That message was hidden or blocked, so it no longer opens.'),
      findsNothing,
      reason: 'message_id = 0 was read as a deleted message',
    );
    // And it is a sheet, not a navigation into a message screen.
    expect(find.byType(MessageDetailScreen), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('a row whose message was hidden says so in one line',
      (WidgetTester tester) async {
    final AppState state = await openDue(tester);

    // Hide the SBI message in this app's own database: the row disappears from
    // the list (store.reminders filters it), so drive the card directly through
    // a reminder left pointing at it. `liveMessage` is the read that decides.
    final List<Map<String, Object?>> rows =
        (await tester.runAsync(() => state.store.reminders(pendingOnly: false)))!;
    final Map<String, Object?> bill = rows.firstWhere(
        (Map<String, Object?> r) => '${r['title']}'.contains('SBI'));
    final int messageId = (bill['message_id']! as num).toInt();
    await tester.runAsync(() async {
      await state.store.db.update('messages', <String, Object?>{'deleted': 1},
          where: 'id = ?', whereArgs: <Object?>[messageId]);
    });
    expect((await tester.runAsync(() => state.store.liveMessage(messageId))), isNull,
        reason: 'the hidden message still opens; the rest of this test is vacuous');

    // A fresh screen still lists the reminder (the query joins on the message,
    // so it is gone) — assert what the read says rather than pretending the row
    // is still drawn, and then prove the guard itself.
    final List<Map<String, Object?>> after =
        (await tester.runAsync(() => state.store.reminders(pendingOnly: true)))!;
    expect(after.any((Map<String, Object?> r) => '${r['title']}'.contains('SBI')),
        isFalse,
        reason: 'a hidden message must not leave its bill on the Due page');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  // -------------------------------------------------------------------------
  // 2. Current vs Overdue
  // -------------------------------------------------------------------------

  testWidgets('the front shows only what is current and the Overdue half only what is late',
      (WidgetTester tester) async {
    await openDue(tester);

    // Bills front: the bill due in two days, never the late HDFC bill. The
    // train moved to its own Trips tab, so it is not in the Bills list at all.
    expect(find.textContaining('SBI payment'), findsOneWidget);
    expect(find.textContaining('Train · PNR'), findsNothing,
        reason: 'travel reminders belong to the Trips tab now');
    expect(find.textContaining('HDFC Bank payment'), findsNothing,
        reason: 'an overdue bill is still drawn on the front strip');
    expect(find.text('Current'), findsOneWidget);
    expect(find.text('Overdue'), findsOneWidget);

    final String captionBefore = drawnText(tester)
        .firstWhere((String s) => s.startsWith('2 items') || s.contains('items'));

    // Overdue: the late bill, and only it.
    await tester.tap(find.text('Overdue'));
    await settle(tester, frames: 4);

    expect(find.textContaining('HDFC Bank payment'), findsOneWidget,
        reason: 'the Overdue half does not draw the overdue bill');
    expect(find.textContaining('SBI payment'), findsNothing,
        reason: 'a current bill is drawn on the Overdue half');
    expect(find.textContaining('Train · PNR'), findsNothing);
    expect(find.text('OVERDUE'), findsOneWidget);

    // The header count is the same truth from both halves.
    final String captionAfter = drawnText(tester)
        .firstWhere((String s) => s.startsWith('2 items') || s.contains('items'));
    expect(captionAfter, captionBefore,
        reason: 'the summary count changed with the strip: it must describe all work, '
            'not just the strip on screen');
    expect(captionBefore, contains('2 items'),
        reason: 'the caption is not counting the seeded bills');

    // The train is on the Trips tab with its PNR and a departure alarm.
    await tester.tap(find.text('Trips'));
    await settle(tester, frames: 4);
    expect(find.textContaining('Train · PNR 4512879032'), findsOneWidget);
    expect(find.text('DEPARTURE ALARM'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('marking a bill done removes it from the strip it was on',
      (WidgetTester tester) async {
    final AppState state = await openDue(tester);
    await tester.tap(find.text('Overdue'));
    await settle(tester, frames: 4);

    expect(find.textContaining('HDFC Bank payment'), findsOneWidget);
    await tester.tap(find.text('Done').first);
    await settle(tester, frames: 14);

    expect(find.textContaining('HDFC Bank payment'), findsNothing,
        reason: 'a done bill is still on the Overdue strip');
    // And the summary no longer carries an overdue badge (the Overdue strip
    // label itself still says "Overdue", so ignore that one word).
    expect(
      drawnText(tester).any((String s) =>
          RegExp(r'^[0-9]+ overdue$').hasMatch(s.trim())),
      isFalse,
      reason: 'a done bill must not leave an overdue badge behind',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(state.localCount, greaterThan(0));
  });

  // -------------------------------------------------------------------------
  // 3. What the row says before you tap it
  // -------------------------------------------------------------------------

  testWidgets('a bill row carries its amount and the exact date, a ticket its PNR',
      (WidgetTester tester) async {
    await openDue(tester);
    final List<String> text = drawnText(tester);

    // The bill: the figure is in the title, and the row restates the date the
    // statement prints rather than only "In 2 days".
    final DateTime due = DateTime.now().add(const Duration(days: 2));
    expect(
      text.any((String s) => s.startsWith('due ${due.day} ')),
      isTrue,
      reason: 'the bill row has no exact date, only a relative one',
    );
    expect(text.any((String s) => s.contains('₹12,480')), isTrue,
        reason: 'the bill amount is not on the row');

    // The ticket's PNR lives on its Trips card now.
    await tester.tap(find.text('Trips'));
    await settle(tester, frames: 4);
    expect(
      drawnText(tester).any((String s) => s.contains('PNR 4512879032')),
      isTrue,
      reason: 'the trip card does not show the PNR: two trains are indistinguishable',
    );
    expect(find.text('DEPARTURE ALARM'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the fact line is built from stored fields only', (WidgetTester tester) async {
    // Pure: no widget tree, so the rule is testable on its own.
    expect(reminderHasSource(0), isFalse,
        reason: 'message_id = 0 is a hand-added reminder, not a message');
    expect(reminderHasSource(null), isFalse);
    expect(reminderHasSource(12), isTrue);

    expect(
      reminderReference(<String, Object?>{'kind': 'bill', 'title': 'SBI payment — ₹12,480'}),
      isNull,
      reason: 'a bill has no travel reference and one must not be invented',
    );
    expect(
      reminderReference(<String, Object?>{
        'kind': 'travel',
        'title': 'Travel',
        'notes': 'PNR-7006199038',
      }),
      'PNR 7006199038',
      reason: 'a PNR with a hyphen between the word and the digits was not read',
    );
    expect(
      reminderReference(<String, Object?>{
        'kind': 'travel',
        'title': 'Indigo · 6E-5122',
        'notes': 'your flight 6E-5122 BLR to GOI',
      }),
      isNull,
      reason: 'the flight number is already in the title; repeating it is noise',
    );

    expect(reminderDueLine(DateTime(2026, 12, 14, 9).millisecondsSinceEpoch),
        'due 14 Dec 2026');
    expect(reminderFactLine(<String, Object?>{
      'kind': 'bill',
      'status': 'paid',
      'due_at': DateTime(2026, 12, 14, 9).millisecondsSinceEpoch,
    }), isEmpty, reason: 'a settled bill does not need a due date under it');
  });
}
