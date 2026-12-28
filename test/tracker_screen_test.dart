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

    // Numbers behind the per-day figure: 80000 balance, 30900 bills, 649 subs.
    expect(find.textContaining('₹48,451 left after bills & subs'), findsOneWidget);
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
