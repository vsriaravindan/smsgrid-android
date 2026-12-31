/// Trips & bookings board: "+N more" must be reachable, and BookMyShow / RedBus
/// / District booking cards must appear in the inbox board and the Tracker's
/// Trips tab with View SMS, Open link and a one-off Remind me.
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

import 'render_screens.dart' show loadFonts;

const String _bms =
    'Confirmed! Booking ID WPFJWG4 Click for ticket/s and other details:'
    'https://in.bookmyshow.com/BMSTNY/DvGw4CK26f - BookMyShow';
const String _redbus =
    'Thank you for choosing redBus for your trip from Chennai to Thanjavur. '
    'Click here to access the GST invoice for your trip https://s.redbus.com/?KRswtc0';
const String _district =
    'Food Order: Your order ID 154 from Vetri E-Square - Thanjavur is confirmed. '
    'Note: . Thank you -DISTRICT';

String _chartDateIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${two(d.year % 100)}';
}

String _dateIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  const List<String> m = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day}-${m[d.month - 1]}-${d.year}';
}

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<AppState> _seed(WidgetTester tester,
    {required bool withTrips, String? irctcChart}) async {
  final AppState state = (await tester.runAsync(() async {
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_trips_board_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/b.db');
    final int now = DateTime.now().millisecondsSinceEpoch;
    Future<void> send(String id, String sender, String body) => store.ingest(
          externalId: id,
          sender: sender,
          body: body,
          receivedAt: now,
          engine: engine,
        );
    if (withTrips) {
      await send(
        'trip1',
        'JM-IRCTCI-S',
        'PNR:5013063932,TRN:16866,DOJ:${_dateIn(1)},Class:SL. '
            'PNR 5013063932 Confirmed. Train 16866, Coach S11, Seat 31. '
            'Check live status: https://www.irctc.co.in/nget/train-search.',
      );
      await send(
        'trip2',
        'JM-IRCTCI-S',
        'PNR:4111188888,TRN:12627,DOJ:${_dateIn(3)},Class:3A. '
            'PNR 4111188888 Confirmed. Train 12627, Coach B4, Seat 12. '
            'Check live status: https://www.irctc.co.in/nget/train-search.',
      );
    }
    if (irctcChart != null) {
      await send('trip_chart', 'VM-IRSMSa-G', irctcChart);
    }
    await send('bms', 'AX-BMSHOW-S', _bms);
    await send('redbus', 'JX-REDBUS-P', _redbus);
    await send('district', 'VA-DSTRKT-S', _district);
    final AppState s = AppState(store: store, engine: engine);
    s.phase = AppPhase.ready;
    s.localCount = await store.messageCount();
    s.unreadCount = await store.unreadCount();
    return s;
  }))!;
  addTearDown(() => tester.runAsync(() async => state.dispose()));
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  testWidgets('inbox banner: every "+N more" trip and booking is reachable from View all',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withTrips: true);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    // Nearest journey keeps its own View SMS; the extra trip + 3 bookings are
    // reachable through one explicit row (the old banner stopped at "+1 more").
    expect(find.text('View SMS'), findsOneWidget);
    expect(find.textContaining('PNR 5013063932'), findsWidgets);
    // The banner states class, coach and seat in labelled fact tiles.
    expect(find.text('CLASS'), findsOneWidget);
    expect(find.text('SL'), findsOneWidget);
    expect(find.text('COACH'), findsOneWidget);
    expect(find.text('S11'), findsOneWidget);
    expect(find.text('SEAT'), findsOneWidget);
    expect(find.text('31'), findsOneWidget);
    expect(find.text('TRAIN'), findsOneWidget);
    expect(find.text('16866'), findsOneWidget);
    expect(find.text('View all 5 trips & bookings'), findsOneWidget);

    await tester.tap(find.text('View all 5 trips & bookings'));
    await tester.pumpAndSettle();

    expect(find.text('Trips & bookings'), findsOneWidget);
    expect(find.text('UPCOMING TRIPS'), findsOneWidget);
    expect(find.text('BOOKINGS'), findsOneWidget);
    // Both trips listed, not only the nearest.
    expect(find.textContaining('PNR 5013063932'), findsWidgets);
    expect(find.textContaining('PNR 4111188888'), findsWidgets);
    // Booking cards for BookMyShow, RedBus, District.
    expect(find.text('BookMyShow · Booking ID WPFJWG4'), findsOneWidget);
    expect(find.text('RedBus · Chennai → Thanjavur'), findsOneWidget);
    expect(find.text('District · 154'), findsOneWidget);
    final Finder sheet = find.byType(BottomSheet);
    expect(find.descendant(of: sheet, matching: find.text('View SMS')), findsNWidgets(5),
        reason: '2 trips + 3 bookings');
    expect(find.descendant(of: sheet, matching: find.text('Open link')), findsNWidgets(2),
        reason: 'BookMyShow + RedBus have links');

    // The second trip's View SMS opens that booking message.
    await tester.tap(find.descendant(of: sheet, matching: find.text('View SMS')).at(1));
    await tester.pumpAndSettle();
    expect(find.byType(MessageDetailScreen), findsOneWidget);
    expect(find.textContaining('PNR 4111188888'), findsWidgets);
    expect(find.text('Ticket details'), findsOneWidget);
    expect(find.text('Coach'), findsOneWidget);
    expect(find.text('B4'), findsOneWidget);
    expect(find.text('Seat'), findsOneWidget);
    expect(find.text('12'), findsOneWidget);
    expect(find.text('Class'), findsOneWidget);
    expect(find.text('3A'), findsOneWidget);
  });

  testWidgets('IRCTC chart SMS: banner, board, tracker and detail show every ticket field',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final String chart = 'PNR-7006199038\n'
        'Trn:22676\n'
        'Dt:${_chartDateIn(1)} Dep.Time-13:00 Hrs.\n'
        'Frm TJ to TBM\n'
        'Cls:3A\n'
        'P1-B5,11\n'
        'Boarding allowed from TJ only\n'
        'Chart Prepared';
    final AppState state = await _seed(tester, withTrips: false, irctcChart: chart);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    // Inbox banner carries every ticket detail as its own labelled tile:
    // class, coach, seat, boarding point, train, route and chart status.
    expect(find.text('CLASS'), findsOneWidget);
    expect(find.text('3A'), findsOneWidget);
    expect(find.text('COACH'), findsOneWidget);
    expect(find.text('B5'), findsOneWidget);
    expect(find.text('SEAT'), findsOneWidget);
    expect(find.text('11'), findsOneWidget);
    expect(find.text('BOARDING'), findsOneWidget);
    expect(find.text('Thanjavur'), findsOneWidget);
    expect(find.text('TRAIN'), findsOneWidget);
    expect(find.text('22676'), findsOneWidget);
    expect(find.text('Thanjavur → Tambaram'), findsOneWidget);
    expect(find.text('CHART'), findsOneWidget);
    expect(find.text('Prepared'), findsOneWidget);

    // The board row repeats them with View SMS.
    await tester.tap(find.text('View all 4 trips & bookings'));
    await tester.pumpAndSettle();
    final Finder sheet = find.byType(BottomSheet);
    expect(find.descendant(of: sheet, matching: find.textContaining('Coach B5')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.textContaining('Board Thanjavur')), findsOneWidget);
    expect(find.descendant(of: sheet, matching: find.textContaining('Chart Prepared')), findsOneWidget);

    // Opening that message shows a structured Ticket details card.
    await tester.tap(find.descendant(of: sheet, matching: find.text('View SMS')).first);
    await tester.pumpAndSettle();
    expect(find.text('Ticket details'), findsOneWidget);
    expect(find.text('PNR'), findsOneWidget);
    expect(find.text('7006199038'), findsOneWidget);
    expect(find.text('Class'), findsOneWidget);
    expect(find.text('3A'), findsOneWidget);
    expect(find.text('Coach'), findsOneWidget);
    expect(find.text('B5'), findsOneWidget);
    expect(find.text('Seat'), findsOneWidget);
    expect(find.text('11'), findsOneWidget);
    expect(find.text('Boarding point'), findsOneWidget);
    expect(find.text('Thanjavur'), findsOneWidget);
    expect(find.text('Train'), findsOneWidget);
    expect(find.text('22676'), findsOneWidget);
    expect(find.text('Route'), findsOneWidget);
    expect(find.text('Thanjavur → Tambaram'), findsOneWidget);
    expect(find.text('Chart'), findsOneWidget);
    expect(find.text('Chart Prepared'), findsOneWidget);
  });

  testWidgets('compact IRCTC SMS shows class, coach, seat and city names',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final String compact = 'PNR:5013063932,TRN:16866,DOJ:${_chartDateIn(1)},SL,'
        'TJ-MS,DP:21:50,Boarding at TJ only,\n'
        'SRI ARAVINDAN V,S4 1,\n'
        'Fare:345,C Fee:11.8+PG.This rail travel is insured.\n'
        '-IRCTC';
    final AppState state = await _seed(tester, withTrips: false, irctcChart: compact);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    // The banner carries every compact ticket detail in its labelled tiles,
    // with city names rather than the bare TJ/MS codes.
    expect(find.text('CLASS'), findsOneWidget);
    expect(find.text('SL'), findsOneWidget);
    expect(find.text('COACH'), findsOneWidget);
    expect(find.text('S4'), findsOneWidget);
    expect(find.text('SEAT'), findsOneWidget);
    // "1" also appears in other counters on screen; pin it to the seat tile.
    expect(
      find.descendant(
        of: find
            .ancestor(of: find.text('SEAT'), matching: find.byType(Column))
            .first,
        matching: find.text('1'),
      ),
      findsOneWidget,
    );
    expect(find.text('BOARDING'), findsOneWidget);
    expect(find.text('Thanjavur'), findsOneWidget);
    expect(find.text('TRAIN'), findsOneWidget);
    expect(find.text('16866'), findsOneWidget);
    expect(find.text('Thanjavur → Chennai Egmore'), findsOneWidget);

    await tester.tap(find.textContaining('PNR 5013063932').first);
    await tester.pumpAndSettle();
    expect(find.text('Ticket details'), findsOneWidget);
    expect(find.text('Class'), findsOneWidget);
    expect(find.text('SL'), findsOneWidget);
    expect(find.text('Coach'), findsOneWidget);
    expect(find.text('S4'), findsOneWidget);
    expect(find.text('Seat'), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('Boarding point'), findsOneWidget);
    expect(find.text('Thanjavur'), findsOneWidget);
    expect(find.text('Route'), findsOneWidget);
    expect(find.text('Thanjavur → Chennai Egmore'), findsOneWidget);
  });

  testWidgets('RedBus travel reminder shows the same time-left tile in the inbox banner',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withTrips: false);
    await tester.runAsync(() async {
      await state.store.ingest(
        externalId: 'redbus_trip',
        sender: 'JX-REDBUS-S',
        body: 'Your RedBus ticket is confirmed! PNR RB1234567, Journey date '
            '${_dateIn(2)} at 22:30, Bengaluru to Chennai. Have a safe journey.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: state.engine,
      );
    });

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    expect(find.text('STATUS'), findsOneWidget);
    expect(find.text('Confirmed'), findsOneWidget);
    expect(find.text('TIME LEFT'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(TravelRemainingTile),
        matching: find.text('2'),
      ),
      findsOneWidget,
    );
    expect(find.text('DAYS LEFT'), findsOneWidget);
    expect(find.textContaining('PNR RB1234567'), findsWidgets);
  });

  testWidgets('inbox banner with only bookings offers View all into the board',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withTrips: false);

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
    ));
    await _settle(tester);

    expect(find.text('Bookings'), findsOneWidget);
    expect(find.text('View all'), findsOneWidget);
    expect(find.textContaining('3 saved'), findsOneWidget);

    await tester.tap(find.text('View all'));
    await tester.pumpAndSettle();
    expect(find.text('Trips & bookings'), findsOneWidget);
    expect(find.text('UPCOMING TRIPS'), findsNothing);
    expect(find.text('BOOKINGS'), findsOneWidget);
    expect(find.text('District · 154'), findsOneWidget);
  });

  testWidgets('Tracker Trips tab lists booking cards and Remind me creates a real reminder',
      (WidgetTester tester) async {
    // Tall viewport so the lazy ListView builds every trip and booking card.
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final AppState state = await _seed(tester, withTrips: true);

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

    await tester.tap(find.text('Trips'));
    await _settle(tester, frames: 6);

    expect(find.textContaining('2 upcoming journeys'), findsOneWidget);
    expect(find.textContaining('Coach S11'), findsWidgets);
    expect(find.textContaining('Seat 31'), findsWidgets);
    expect(find.textContaining('Class SL'), findsWidgets);
    expect(find.textContaining('3 bookings'), findsOneWidget);
    expect(find.text('BOOKINGS & OUTINGS'), findsOneWidget);
    expect(find.text('BookMyShow · Booking ID WPFJWG4'), findsOneWidget);
    expect(find.text('RedBus · Chennai → Thanjavur'), findsOneWidget);
    expect(find.text('District · 154'), findsOneWidget);
    expect(find.text('Remind me'), findsNWidgets(3));
    expect(find.text('Open link'), findsNWidgets(2));

    // Remind me → pick "In 1 hour" → a real alarm-backed reminder exists.
    final Finder remind = find.text('Remind me').first;
    await tester.ensureVisible(remind);
    await tester.tap(remind);
    await tester.pumpAndSettle();
    expect(find.textContaining('Remind me · '), findsOneWidget);
    await tester.tap(find.text('In 1 hour'));
    await tester.pumpAndSettle();
    await _settle(tester, frames: 6);

    expect(find.textContaining('Reminder set for'), findsOneWidget);
    final List<Map<String, Object?>> reminders =
        (await tester.runAsync(() => state.store.reminders(pendingOnly: true)))!;
    final Map<String, Object?> created = reminders.firstWhere(
      (Map<String, Object?> r) =>
          (r['kind'] as String?) == 'custom' &&
          '${r['notes'] ?? ''}'.startsWith('From SMS · '),
    );
    final int now = DateTime.now().millisecondsSinceEpoch;
    expect((created['due_at'] as num).toInt(), greaterThan(now));
    expect((created['notify_at'] as num?)?.toInt(), greaterThan(now),
        reason: 'the reminder is armed through the normal alarm scheduler');
  });
}
