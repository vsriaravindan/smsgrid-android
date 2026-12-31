/// PNR status replies and chart-preparation SMS update the existing trip card.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/pnr_status.dart';

late RulesEngine engine;

Future<Store> freshStore() async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_pnr');
  addTearDown(() => dir.delete(recursive: true));
  final Store store = await Store.open(path: '${dir.path}/db.sqlite');
  addTearDown(store.close);
  return store;
}

String _futureDate() {
  final DateTime d = DateTime.now().add(const Duration(days: 3));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${d.year}';
}

String _initialBooking(String pnr, String date) => '''
PNR $pnr
Train : 16866 UZHAVAN EXPRESS
Journey Dt : $date 21:50
BoardingStn : TJ
ReservedUpTo : MS
CLASS : SL
P1 : Booking Status : GNWL/65/GN ; Current Status : GNWL/65/GN
ChartStatus : Chart Not Prepared
Remark: CHART NOT DONE
Download RailOne for latest updates
Please call 139 for any assistance.''';

String _chartPrepared(String pnr, String date) => '''
PNR $pnr
Train : 16866 UZHAVAN EXPRESS
Journey Dt : $date 21:50
BoardingStn : TJ
ReservedUpTo : MS
CLASS : SL
P1 : Booking Status : GNWL/65/GN ; Current Status : CNF/S5/47/SL
ChartStatus : Chart Prepared
Remark: CUR BKG ENABLED
Coach Position: https://enquiry.indianrail.gov.in/mntes/C?u=abc
Download RailOne for latest updates
Please call 139 for any assistance.''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  test('chart-prepared / 139 reply parses current status, coach and seat', () {
    final String date = _futureDate();
    final Reminder? r = extractReminder(
      _chartPrepared('1013097149', date),
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    expect(r, isNotNull);
    expect(r!.kind, 'travel');
    expect(r.pnr, '1013097149');
    expect(r.issuer, 'pnr:1013097149');
    expect(r.trainNo, '16866');
    expect(r.trainName, 'UZHAVAN EXPRESS');
    expect(r.travelClass, 'SL');
    expect(r.fromStation, 'TJ');
    expect(r.toStation, 'MS');
    expect(r.boardingPoint, 'TJ');
    expect(r.chartStatus, 'Chart Prepared');
    expect(r.ticketStatus, 'Confirmed');
    expect(r.bookingStatus, 'WL 65');
    expect(r.coach, 'S5');
    expect(r.seat, '47');
    expect(r.dueAt, isNotNull);
    expect(r.statusCheckedAt, isNotNull);
  });

  test('initial WL booking has no seat and records the booking status', () {
    final String date = _futureDate();
    final Reminder? r = extractReminder(
      _initialBooking('1013097149', date),
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    expect(r, isNotNull);
    expect(r!.ticketStatus, 'WL 65');
    expect(r.bookingStatus, 'WL 65');
    expect(r.coach, isNull);
    expect(r.seat, isNull);
    expect(r.chartStatus, 'Chart Not Prepared');
    expect(r.fromStation, 'TJ');
    expect(r.toStation, 'MS');
  });

  test('chart SMS updates the same reminder and keeps one trip', () async {
    final Store store = await freshStore();
    final String date = _futureDate();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'irctc_booking',
      sender: 'VM-IRCTC',
      body: _initialBooking('1013097149', date),
      receivedAt: now - 60000,
      read: true,
      engine: engine,
    );
    List<Map<String, Object?>> trips =
        await store.upcomingTravel(nowMs: now - 3600000);
    expect(trips, hasLength(1));
    expect(trips.first['coach'], isNull);
    expect(trips.first['ticket_status'], 'WL 65');
    final int originalMessageId = ((trips.first['message_id'])! as num).toInt();

    await store.ingest(
      externalId: 'irctc_chart',
      sender: 'VM-IRCTC',
      body: _chartPrepared('1013097149', date),
      receivedAt: now,
      read: false,
      engine: engine,
    );
    trips = await store.upcomingTravel(nowMs: now - 3600000);
    expect(trips, hasLength(1), reason: 'chart SMS must update, not duplicate');
    final Map<String, Object?> trip = trips.first;
    expect(trip['ticket_status'], 'Confirmed');
    expect(trip['booking_status'], 'WL 65');
    expect(trip['coach'], 'S5');
    expect(trip['seat'], '47');
    expect(trip['chart_status'], 'Chart Prepared');
    expect(trip['pnr_checked_at'], now);
    expect(trip['vehicle_no'], '16866');
    expect(trip['train_name'], 'UZHAVAN EXPRESS');
    expect(trip['message_id'], originalMessageId,
        reason: 'View SMS still opens the booking the trip came from');
  });

  test('139 reply without a journey date still updates by PNR', () async {
    final Store store = await freshStore();
    final String date = _futureDate();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'irctc_booking',
      sender: 'VM-IRCTC',
      body: _initialBooking('1013097149', date),
      receivedAt: now - 60000,
      read: true,
      engine: engine,
    );
    await store.ingest(
      externalId: 'pnr_reply',
      sender: '139',
      body: 'PNR 1013097149\nBooking Status : GNWL/65/GN ; '
          'Current Status : CNF/S5/47/SL\nChartStatus : Chart Prepared',
      receivedAt: now + 5000,
      read: false,
      engine: engine,
    );
    final List<Map<String, Object?>> trips =
        await store.upcomingTravel(nowMs: now - 3600000);
    expect(trips, hasLength(1));
    expect(trips.first['ticket_status'], 'Confirmed');
    expect(trips.first['booking_status'], 'WL 65');
    expect(trips.first['coach'], 'S5');
    expect(trips.first['seat'], '47');
    expect(trips.first['chart_status'], 'Chart Prepared');
    expect(trips.first['pnr_checked_at'], now + 5000);
  });

  test('sendPnrStatusQuery sends PNR to 139 and stamps the reminder', () async {
    const MethodChannel smsChannel = MethodChannel('test.smsgrid/pnr');
    const MethodChannel permChannel =
        MethodChannel('flutter.baseflow.com/permissions/methods');
    final List<Map<Object?, Object?>> sent = <Map<Object?, Object?>>[];
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(smsChannel, (MethodCall call) async {
      if (call.method == 'sendStatusSms') {
        sent.add(call.arguments as Map<Object?, Object?>);
      }
      return null;
    });
    messenger.setMockMethodCallHandler(permChannel, (MethodCall call) async {
      if (call.method == 'checkPermissionStatus') return 1;
      if (call.method == 'requestPermissions') {
        final List<Object?> asked = call.arguments as List<Object?>;
        return <int, int>{for (final Object? v in asked) (v! as num).toInt(): 1};
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(smsChannel, null);
      messenger.setMockMethodCallHandler(permChannel, null);
    });

    final Store store = await freshStore();
    final String date = _futureDate();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'irctc_booking',
      sender: 'VM-IRCTC',
      body: _initialBooking('1013097149', date),
      receivedAt: now - 60000,
      read: true,
      engine: engine,
    );
    final List<Map<String, Object?>> trips =
        await store.upcomingTravel(nowMs: now - 3600000);
    final int id = ((trips.first['id'])! as num).toInt();
    final AppState state = AppState(
      store: store,
      engine: engine,
      bridge: SmsBridge(channel: smsChannel),
    );
    addTearDown(state.dispose);
    await state.setDefaultSimSubscriptionId(7);
    final String? error = await state.sendPnrStatusQuery(
      reminderId: id,
      pnr: '1013097149',
    );
    expect(error, isNull);
    expect(sent, hasLength(1));
    expect(sent.first['to'], '139');
    expect(sent.first['body'], 'PNR 1013097149');
    expect(sent.first['subscriptionId'], 7,
        reason: 'the 139 SMS follows the app default SIM setting');
    final List<Map<String, Object?>> after =
        await store.upcomingTravel(nowMs: now - 3600000);
    expect(after.first['pnr_checked_at'], isNotNull);
  });

  test('pnrSmsAdvice reads the operator plan from stored SMS', () async {
    final Store store = await freshStore();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'jio_data_alert',
      sender: 'JT-JioPay-S',
      body: 'Data usage Alert!\n50% of your daily data used as of 31-Dec-26 '
          '13:10\nJio Number: 8610097064\nDaily Quota: 2.50 GB\n'
          'For data saving tips: http://tiny.jio.com/Savingasm',
      receivedAt: now - 3600000,
      read: true,
      engine: engine,
    );
    await store.ingest(
      externalId: 'jio_recharge',
      sender: 'JK-JIOSVC-S',
      body: "Congratulations! Your Rs. 3599 recharge is successful. "
          "You have unlocked Jio's 10th Anniversary Offer.",
      receivedAt: now - 2 * 86400000,
      read: true,
      engine: engine,
    );
    final AppState state = AppState(
      store: store,
      engine: engine,
      bridge: SmsBridge(channel: const MethodChannel('test.smsgrid/none')),
    );
    addTearDown(state.dispose);
    final advice = await state.pnrSmsAdvice(nowMs: now);
    expect(advice.provider, 'Jio');
    expect(advice.planLabel, 'Jio ₹3599 · 365 days · 2.5 GB/day');
    expect(advice.hasFreeSms, isTrue);
    expect(advice.smsPerDay, 100);
    expect(advice.headline, 'Free SMS within India');
  });

  test('status line shows current Confirmed status, not stale WL booking', () {
    expect(
      currentStatusText(<String, Object?>{
        'ticket_status': 'Confirmed',
        'booking_status': 'WL 65',
      }),
      'Current status: Confirmed',
    );
    expect(
      currentStatusText(<String, Object?>{
        'ticket_status': 'WL 65',
        'booking_status': 'WL 65',
      }),
      'Current status: WL 65',
    );
    expect(
      currentStatusText(<String, Object?>{'booking_status': 'WL 65'}),
      'Booking status: WL 65',
    );
  });

  test('markPnrChecked records when the status was requested', () async {
    final Store store = await freshStore();
    final String date = _futureDate();
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'irctc_booking',
      sender: 'VM-IRCTC',
      body: _initialBooking('1013097149', date),
      receivedAt: now - 60000,
      read: true,
      engine: engine,
    );
    final List<Map<String, Object?>> trips =
        await store.upcomingTravel(nowMs: now - 3600000);
    final int id = ((trips.first['id'])! as num).toInt();
    await store.markPnrChecked(id, now + 1234);
    final List<Map<String, Object?>> after =
        await store.upcomingTravel(nowMs: now - 3600000);
    expect(after.first['pnr_checked_at'], now + 1234);
  });
}
