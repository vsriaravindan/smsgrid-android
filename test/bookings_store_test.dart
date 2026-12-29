/// Store behaviour for booking cards (BookMyShow, RedBus, District, TicketNew,
/// IRCTC UTS): ingest, dedupe, hiding, dated → travel reminder, and the v17→v18
/// backfill from messages already stored.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const String _bms =
    'Confirmed! Booking ID WPFJWG4 Click for ticket/s and other details:'
    'https://in.bookmyshow.com/BMSTNY/DvGw4CK26f - BookMyShow';
const String _bmsDup =
    'Confirmed! Booking ID WLTDW5P; F&B Order ID 1991769 Click for ticket/s, '
    'offers and details:https://in.bookmyshow.com/BMSTNY/uO0qAtCMdz - BookMyShow';
const String _redbus =
    'Thank you for choosing redBus for your trip from Chennai to Thanjavur. '
    'Click here to access the GST invoice for your trip https://s.redbus.com/?KRswtc0';
const String _district =
    'Food Order: Your order ID 154 from Vetri E-Square - Thanjavur is confirmed. '
    'Note: . Thank you -DISTRICT';
const String _ticketNew =
    'Hi, your food order for Vetri E-Square - Thanjavur is confirmed. Order No:894, '
    'Total: Rs.100. Details: fborder.ticketnew.com/invoice/84b3869b - Ticketnew';
const String _uts =
    'Unreserved Ticket with Reference ID 5681238826374293 is booked. Please check My '
    'Bookings to get ticket details. This message does not provide authorisation to travel.IR-CRIS';

String _dateIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  const List<String> m = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day} ${m[d.month - 1]} ${d.year}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RulesEngine engine;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  test('booking SMS become cards, duplicates fold, OTPs are ignored', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_bookings_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/b.db');
    addTearDown(store.close);
    final int now = DateTime.now().millisecondsSinceEpoch;
    Future<void> send(String id, String sender, String body, int agoSec) =>
        store.ingest(
          externalId: id,
          sender: sender,
          body: body,
          receivedAt: now - agoSec * 1000,
          engine: engine,
        );

    await send('bms1', 'AX-BMSHOW-S', _bms, 100);
    // Same booking texted by a second short code: one card, not two.
    await send('bms2', 'VA-BMSHOW-S', _bms, 90);
    await send('bms3', 'JD-BMSHOW-S', _bmsDup, 80);
    await send('bms_otp', 'VM-BMSHOW-T',
        '173778 is your OTP to continue on BookMyShow. OTP is confidential. /GTvgWSS8DQ', 70);
    await send('redbus', 'JX-REDBUS-P', _redbus, 60);
    await send('redbus_promo', 'VM-REDBUS-P',
        'Hey! Do not let the money waiting in your redBus wallet go to waste. Book a trip now!', 55);
    await send('district', 'VA-DSTRKT-S', _district, 50);
    await send('tkt', 'VD-TKTNEW-S', _ticketNew, 40);
    await send('uts', 'JX-IRSMSa-S', _uts, 30);

    final List<Map<String, Object?>> rows = await store.bookingsWithSource();
    expect(rows, hasLength(6),
        reason: '2 BookMyShow + RedBus + District + TicketNew + IRCTC UTS, duplicates/OTPs excluded');
    final Map<String, Map<String, Object?>> byBrand = <String, Map<String, Object?>>{
      for (final Map<String, Object?> r in rows) '${r['brand']}|${r['ref'] ?? ''}': r,
    };
    expect(byBrand.keys, containsAll(<String>[
      'BookMyShow|WPFJWG4',
      'BookMyShow|WLTDW5P',
      'RedBus|',
      'District|154',
      'TicketNew|894',
      'IRCTC UTS|5681238826374293',
    ]));
    // Newest confirmation first among undated bookings.
    expect(rows.first['brand'], 'IRCTC UTS');
    final Map<String, Object?> redbus =
        rows.firstWhere((Map<String, Object?> r) => r['brand'] == 'RedBus');
    expect(redbus['from_place'], 'Chennai');
    expect(redbus['to_place'], 'Thanjavur');
    expect(redbus['url'], 'https://s.redbus.com/?KRswtc0');
    final Map<String, Object?> district =
        rows.firstWhere((Map<String, Object?> r) => r['brand'] == 'District');
    expect(district['detail'], 'Vetri E-Square - Thanjavur');
    // Every row points back at its source SMS, so View SMS works.
    expect(((rows.first['message_id_ref'] as num?) ?? 0).toInt(), greaterThan(0));
    expect('${rows.first['body'] ?? ''}', contains('Unreserved Ticket'));
  });

  test('hiding the source message hides the booking derived from it', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_bookings_hide_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/h.db');
    addTearDown(store.close);
    await store.ingest(
      externalId: 'redbus',
      sender: 'JX-REDBUS-P',
      body: _redbus,
      receivedAt: DateTime.now().millisecondsSinceEpoch,
      engine: engine,
    );
    expect(await store.bookingsWithSource(), hasLength(1));
    final Map<String, Object?> live =
        (await store.bookingsWithSource()).first;
    final int messageId = ((live['message_id_ref'] as num?) ?? 0).toInt();

    await store.deleteMessage(messageId);

    expect(await store.bookingsWithSource(), isEmpty,
        reason: 'a hidden message must not keep showing as a booking');
  });

  test('a dated booking becomes a travel reminder with an alarm, not a booking card', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_bookings_dated_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/d.db');
    addTearDown(store.close);
    final int now = DateTime.now().millisecondsSinceEpoch;
    await store.ingest(
      externalId: 'bms_dated',
      sender: 'AX-BMSHOW-S',
      body: 'Confirmed! Booking ID QWE1234 Show on ${_dateIn(20)} 7:30 PM at PVR: '
          'https://in.bookmyshow.com/BMSTNY/abc - BookMyShow',
      receivedAt: now,
      engine: engine,
    );

    expect(await store.bookingsWithSource(), isEmpty,
        reason: 'a dated booking is a journey in Trips, not a second booking card');
    final List<Map<String, Object?>> trips =
        await store.upcomingTravel(nowMs: now);
    expect(trips, hasLength(1));
    expect('${trips.first['title']}', contains('BookMyShow · Booking ID QWE1234'));
    expect((trips.first['due_at'] as num).toInt(), greaterThan(now));
    expect(((trips.first['notify_at'] as num?) ?? 0).toInt(), greaterThan(now),
        reason: 'the departure alarm is armed automatically');
  });

  test('a v17 database gains the bookings table and backfills stored SMS on upgrade',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_bookings_v18_');
    addTearDown(() => dir.delete(recursive: true));
    final String path = '${dir.path}/up.db';

    final Store old = await Store.open(path: path);
    final int now = DateTime.now().millisecondsSinceEpoch;
    for (final (String id, String sender, String body) in <(String, String, String)>[
      ('bms', 'AX-BMSHOW-S', _bms),
      ('bmsdup', 'VA-BMSHOW-S', _bmsDup),
      ('redbus', 'JX-REDBUS-P', _redbus),
      ('district', 'VA-DSTRKT-S', _district),
      ('tkt', 'VD-TKTNEW-S', _ticketNew),
      ('uts', 'JX-IRSMSa-S', _uts),
    ]) {
      await old.ingest(
        externalId: id,
        sender: sender,
        body: body,
        receivedAt: now,
        engine: engine,
      );
    }
    // Simulate the previous release: no bookings table, schema version 17.
    await old.db.execute('DROP TABLE bookings');
    await old.db.execute('PRAGMA user_version = 17');
    await old.close();

    final Store upgraded = await Store.open(path: path);
    addTearDown(upgraded.close);
    expect(await upgraded.db.getVersion(), kSchemaVersion);
    final List<Map<String, Object?>> rows = await upgraded.bookingsWithSource();
    expect(rows, hasLength(6),
        reason: 'all six stored booking messages (BMS ×2, RedBus, District, TicketNew, UTS) resurface');
    expect(rows.map((Map<String, Object?> r) => r['brand']).toSet(),
        containsAll(<String>['BookMyShow', 'RedBus', 'District', 'TicketNew', 'IRCTC UTS']));
  });
}
