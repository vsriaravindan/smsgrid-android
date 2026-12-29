/// Tracker screen: safe-to-spend, subscriptions and trip departure alarms.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/tracker.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/format.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

import 'render_screens.dart' show loadFonts;

const int _kDay = 86400000;
const Size _kPhone = Size(390, 900);

Future<void> _settle(WidgetTester tester, {int frames = 8}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

/// Safe-to-spend the screen should show for the seed, computed from the same
/// data with the same core functions instead of a hard-coded sum. The seeded
/// Netflix charge lands on the 15th-relative date; on the 27th–29th of a month
/// it shares a day with the salary credit, so which balance is latest (80,000
/// or 78,702) flips with the calendar. A hard-coded expectation failed on such
/// days with no app defect at all.
String _expectedAmount = '';
String _expectedLeft = '';

Future<AppState> _seedTracker(WidgetTester tester) async {
  tester.view.physicalSize = _kPhone;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final AppState state = (await tester.runAsync(() async {
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_tracker_');
    final Store store = await Store.open(path: '${dir.path}/tracker.db');
    final int now = DateTime.now().millisecondsSinceEpoch;

    Future<void> send(String id, String sender, String body, int at) =>
        store.ingest(
          externalId: id,
          sender: sender,
          body: body,
          receivedAt: at,
          engine: engine,
        );

    String on(int days) {
      final DateTime d = DateTime.now().add(Duration(days: days));
      const List<String> m = <String>[
        'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
        'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
      ];
      return '${d.day} ${m[d.month - 1]} ${d.year}';
    }

    // Two bills: one due in two days, one three days late.
    await send('bill_current', 'VM-SBIIB',
        'Your SBI credit card bill of Rs 12,480 is due on ${on(2)}. '
        'Pay now to avoid late fees.', now - 3600000);
    await send('bill_late', 'VM-HDFCBK',
        'Your HDFC Bank Credit Card XX3344 statement has been generated. '
        'Total due Rs 18,420.00, due date ${on(-3)}.', now - 30 * _kDay);

    // Salary on the 15th of the last two months and this month: payday is the
    // 15th, so the next payday is at most a month away.
    final DateTime nowD = DateTime.fromMillisecondsSinceEpoch(now);
    for (int i = 0; i < 3; i++) {
      final DateTime d = DateTime(nowD.year, nowD.month - i, 15, 10);
      if (d.isAfter(nowD)) continue;
      await send('salary_$i', 'VM-ICICIB',
          'Rs 50,000.00 credited to A/c XX4321 by Salary. Avl Bal Rs 80,000.00.',
          d.millisecondsSinceEpoch);
    }

    // Netflix: two consistent monthly charges, last one 14 days ago, so the
    // next expected charge falls before the 15th payday.
    await send('netflix_1', 'VM-HDFCBK',
        'Rs 649.00 debited from A/c XX4321 at NETFLIX. Avl Bal Rs 79,351.00.',
        now - 44 * _kDay);
    await send('netflix_2', 'VM-HDFCBK',
        'Rs 649.00 debited from A/c XX4321 at NETFLIX. Avl Bal Rs 78,702.00.',
        now - 14 * _kDay);

    // A train ticket tomorrow with a PNR and a seat.
    await send('train', 'VM-IRCTCB',
        'PNR 4512879032 Confirmed. Train 12627 KARNATAKA EXP, SBC to NDLS, '
        '${on(1)} 19:20, Coach S4 Seat 32 (Confirmed). Happy journey!',
        now - 7200000);

    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> accounts = await store.latestBalances();
    final double balance = accounts.fold<double>(
      0,
      (double sum, Map<String, Object?> r) =>
          sum + (((r['balance'] as num?) ?? 0).toDouble()),
    );
    final SafeToSpend safe = safeToSpend(
      balance: balance,
      reminders: await store.reminders(pendingOnly: true),
      subscriptions: detectSubscriptions(
        await store.subscriptionCandidates(),
        nowMs: nowMs,
      ),
      payday: detectPayday(await store.incomeCandidates(), nowMs: nowMs),
      nowMs: nowMs,
    );
    _expectedAmount = money(safe.spendable);
    _expectedLeft = '$_expectedAmount left after bills & subs';

    final AppState s = AppState(store: store, engine: engine);
    s.phase = AppPhase.ready;
    s.localCount = await store.messageCount();
    s.unreadCount = await store.unreadCount();
    s.deviceCount = s.localCount;
    s.synced = true;
    return s;
  }))!;
  await tester.pumpWidget(MaterialApp(
    theme: themeFor(Skin.darkSkin),
    home: SkinScope(
      skin: Skin.darkSkin,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Aurora(child: RemindersScreen(state: state)),
      ),
    ),
  ));
  await _settle(tester);
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  testWidgets('Tracker shows safe-to-spend and its tabs', (WidgetTester tester) async {
    final AppState state = await _seedTracker(tester);

    expect(find.text('Tracker'), findsOneWidget);
    expect(find.text('SAFE TO SPEND'), findsOneWidget);
    expect(find.text('Bills'), findsOneWidget);
    expect(find.text('Subscriptions'), findsOneWidget);
    expect(find.text('Trips'), findsOneWidget);
    expect(find.text('Parcels'), findsOneWidget);

    // The figure behind the per-day number, computed from the seeded data.
    expect(find.textContaining(_expectedLeft), findsOneWidget);
    expect(find.textContaining('2 items'), findsOneWidget);
    expect(find.text('1 overdue'), findsOneWidget);

    // Subscriptions tab lists the detected Netflix charge with its total.
    await tester.tap(find.text('Subscriptions'));
    await _settle(tester, frames: 4);
    expect(find.text('MONTHLY COMMITMENTS'), findsOneWidget);
    expect(find.textContaining(RegExp('netflix', caseSensitive: false)), findsOneWidget);
    expect(find.text('₹649'), findsWidgets);
    expect(find.textContaining('1 subscription'), findsOneWidget);

    // Trips tab shows the timeline and the departure alarm lead chips.
    await tester.tap(find.text('Trips'));
    await _settle(tester, frames: 4);
    expect(find.text('DEPARTURE ALARM'), findsOneWidget);
    expect(find.text('NEXT'), findsOneWidget,
        reason: 'the upcoming trip timeline must mark the stage it is waiting on');
    expect(find.textContaining('PNR 4512879032'), findsWidgets);
    final List<Map<String, Object?>> seededRows =
        (await tester.runAsync(() => state.store.reminders()))!;
    final int tripId = (seededRows
        .firstWhere((Map<String, Object?> r) => r['kind'] == 'travel')['id']! as num)
        .toInt();
    final Finder leadChip = find.byKey(ValueKey<String>('trip-lead-$tripId-180'));
    expect(leadChip, findsOneWidget,
        reason: 'the 3-hours lead chip must be on the trip card');

    // Choosing 3 hours updates the reminder so the alarm is re-armed.
    await tester.tap(leadChip);
    await _settle(tester, frames: 6);
    final List<Map<String, Object?>> rows =
        (await tester.runAsync(() => state.store.reminders()))!;
    final Map<String, Object?> trip =
        rows.firstWhere((Map<String, Object?> r) => r['kind'] == 'travel');
    expect((trip['lead_minutes'] as num).toInt(), 180);
    final int due = (trip['due_at'] as num).toInt();
    expect((trip['notify_at'] as num).toInt(), tripAlarmAt(due, 180));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('departed journeys and stale deliveries move to History',
      (WidgetTester tester) async {
    tester.view.physicalSize = _kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = (await tester.runAsync(() async {
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_history_');
      final Store store = await Store.open(path: '${dir.path}/history.db');
      final int now = DateTime.now().millisecondsSinceEpoch;

      await store.addManualReminder(
        title: 'Train · PNR 1111222233',
        dueAt: now + 2 * _kDay,
        kind: 'travel',
      );
      await store.addManualReminder(
        title: 'Train · PNR 4343043857',
        dueAt: now - 20 * _kDay,
        kind: 'travel',
      );
      await store.ingest(
        externalId: 'ofd_old',
        sender: 'AD-EKART',
        body: 'Your Ekart shipment FMPC2041883211 is out for delivery today.',
        receivedAt: now - 10 * _kDay,
        engine: engine,
      );
      await store.ingest(
        externalId: 'transit_new',
        sender: 'AD-EKART',
        body: 'Your Ekart shipment FMPC2041883212 is in transit.',
        receivedAt: now - 1 * _kDay,
        engine: engine,
      );
      final AppState s = AppState(store: store, engine: engine);
      s.phase = AppPhase.ready;
      s.localCount = await store.messageCount();
      s.unreadCount = await store.unreadCount();
      s.deviceCount = s.localCount;
      s.synced = true;
      return s;
    }))!;
    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(
        skin: Skin.darkSkin,
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: Aurora(child: RemindersScreen(state: state)),
        ),
      ),
    ));
    await _settle(tester);

    // Trips: only the upcoming journey is active; the departed one is hidden.
    await tester.tap(find.text('Trips'));
    await _settle(tester, frames: 4);
    expect(find.textContaining('PNR 1111222233'), findsWidgets);
    expect(find.textContaining('4343043857'), findsNothing,
        reason: 'a journey whose time passed must not sit in the active Trips tab');
    expect(find.text('DEPARTURE ALARM'), findsOneWidget);

    // Parcels: the old out-for-delivery parcel is hidden; the fresh one stays.
    await tester.tap(find.text('Parcels'));
    await _settle(tester, frames: 4);
    expect(find.textContaining('FMPC2041883212'), findsOneWidget);
    expect(find.textContaining('FMPC2041883211'), findsNothing,
        reason: 'an out-for-delivery parcel from 10 days ago is history');
    expect(find.text('Stage 3 of 5 · In transit'), findsOneWidget);
    expect(find.text('Out for delivery'), findsOneWidget,
        reason: 'every stage must carry its name, not a bare dot');

    // Show history: the completed journey and the old parcel reappear, clearly
    // labelled, and the completed journey has no alarm picker.
    await tester.tap(find.byTooltip('Show history'));
    await _settle(tester, frames: 8);
    expect(find.text('HISTORY'), findsOneWidget);
    expect(find.textContaining('FMPC2041883211'), findsOneWidget);
    expect(find.textContaining('moved to History'), findsOneWidget);
    expect(find.text('Stage 4 of 5 · Out for delivery'), findsOneWidget);

    await tester.tap(find.text('Trips'));
    await _settle(tester, frames: 4);
    expect(find.textContaining('4343043857'), findsWidgets);
    expect(find.text('Journey completed'), findsOneWidget);
    expect(find.text('JOURNEY COMPLETED'), findsOneWidget);
    expect(find.text('DEPARTURE ALARM'), findsOneWidget,
        reason: 'only the upcoming trip should offer an alarm; the completed one must not');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('Hide all figures can be turned back on from the Tracker header',
      (WidgetTester tester) async {
    final AppState state = await _seedTracker(tester);
    await tester.runAsync(() => state.setHideNumbers(true));
    await _settle(tester, frames: 3);

    expect(find.textContaining(_expectedAmount), findsNothing);
    expect(find.textContaining('•••• left after bills & subs'), findsOneWidget);

    // One tap on the eye brings every figure back, and persists the choice.
    await tester.tap(find.byTooltip('Show figures'));
    await _settle(tester, frames: 6);
    expect(find.textContaining(_expectedLeft), findsOneWidget);
    expect(state.numbersHidden, isFalse);
    final String? saved = await tester.runAsync<String?>(
        () => state.store.getSetting('hide_numbers'));
    expect(saved, '0');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('fingerprint lock hides only balances and offers Reveal balances',
      (WidgetTester tester) async {
    final AppState state = await _seedTracker(tester);
    state.biometricLock = true;
    state.balanceUnlocked = false;
    state.notifyListeners();
    await _settle(tester, frames: 3);

    expect(state.numbersHidden, isFalse,
        reason: 'the fingerprint switch promises amounts and totals still show');
    expect(state.balancesHidden, isTrue);
    expect(find.textContaining('$_expectedAmount left after bills'), findsNothing,
        reason: 'balance-derived safe-to-spend must hide while locked');
    expect(find.textContaining('•••• left after bills & subs'), findsOneWidget);
    expect(find.text('Reveal balances'), findsOneWidget);
    expect(find.text('₹30,900'), findsOneWidget,
        reason: 'bill amounts are not balances and stay readable');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('a subscription can be hidden and restored with Undo',
      (WidgetTester tester) async {
    final AppState state = await _seedTracker(tester);
    await tester.tap(find.text('Subscriptions'));
    await _settle(tester, frames: 4);

    expect(find.text('MONTHLY COMMITMENTS'), findsOneWidget);
    await tester.tap(find.byTooltip('Subscription options').first);
    await _settle(tester, frames: 4);
    await tester.tap(find.text('Not a subscription'));
    await _settle(tester, frames: 6);

    expect(find.text('No subscriptions detected'), findsOneWidget);
    final String saved =
        (await tester.runAsync<String?>(
            () => state.store.getSetting('ignored_subscriptions'))) ?? '';
    expect(saved, contains('netflix'));

    await tester.tap(find.text('Undo'));
    await _settle(tester, frames: 6);
    expect(find.text('MONTHLY COMMITMENTS'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
