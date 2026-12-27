/// Regression tests for the owner's full-corpus audit (3,267 messages):
/// IRCTC seat/time, reminder dedupe, failed movements, deliveries, OTP noise
/// and bank labels.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/bank_names.dart';
import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

late RulesEngine engine;

const String kIrctcChart =
    'PNR-7006199038 | Trn:22676 | Dt:04-12-26 Dep.Time-13:00 Hrs. | Frm TJ to TBM | '
    'Cls:3A | P1-B5,11 | Boarding allowed from TJ only | Chart Prepared | '
    'Url for coach position: https://enquiry.indianrail.gov.in/mntes/C?u=ggklkN7xNeifggkNpj  | '
    'Download RailOne for latest updates https://railone.indianrailways.gov.in  | '
    'For Enquiry/Complaint/Assistance, please dial 139 IR-CRIS';

Future<Store> tempStore(String name) async {
  final Directory dir = await Directory.systemTemp.createTemp('cf_$name');
  addTearDown(() => dir.delete(recursive: true));
  final Store s = await Store.open(path: '${dir.path}/t.db');
  addTearDown(s.close);
  return s;
}

Future<bool> add(Store s, String body,
    {String sender = 'VM-HDFCBK', String? id, int? at}) {
  return s.ingest(
    externalId: id ?? 'x_${body.hashCode}_${at ?? 0}',
    sender: sender,
    body: body,
    receivedAt: at ?? DateTime.now().millisecondsSinceEpoch,
    engine: engine,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('IRCTC chart message', () {
    test('carries seat, coach, train, class, route and the IST departure time', () {
      final int now = DateTime.utc(2026, 12, 3, 10).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(kIrctcChart, nowMs: now);
      expect(r, isNotNull);
      expect(r!.kind, 'travel');
      expect(r.title, 'IRCTC · PNR 7006199038');
      expect(r.pnr, '7006199038');
      expect(r.coach, 'B5');
      expect(r.seat, '11');
      expect(r.trainNo, '22676');
      expect(r.travelClass, '3A');
      expect(r.fromStation, 'TJ');
      expect(r.toStation, 'TBM');
      // 04 Dec 2026 13:00 IST == 07:30 UTC.
      expect(r.dueAt, DateTime.utc(2026, 12, 4, 7, 30).millisecondsSinceEpoch);
      expect(r.issuer, 'pnr:7006199038');
    });

    test('fact line shows seat and IST departure, not a 5:30-shifted time', () {
      final Map<String, Object?> row = <String, Object?>{
        'kind': 'travel',
        'title': 'IRCTC · PNR 7006199038',
        'due_at': DateTime.utc(2026, 12, 4, 7, 30).millisecondsSinceEpoch,
        'status': 'pending',
        'coach': 'B5',
        'seat': '11',
        'vehicle_no': '22676',
        'travel_class': '3A',
        'from_code': 'TJ',
        'to_code': 'TBM',
        'ref_no': '7006199038',
      };
      final String line = reminderFactLine(row);
      expect(line, contains('departs 4 Dec 2026, 1:00 PM'));
      expect(line, contains('Coach B5 · Seat 11'));
      expect(line, contains('No. 22676'));
      expect(line, contains('3A'));
      expect(line, contains('TJ → TBM'));
      expect(reminderReference(row), isNull,
          reason: 'PNR is already in the title, not repeated on the fact line');
    });

    test('RAC seat form P1-RC,B5,47 still yields coach and berth', () {
      final String body = kIrctcChart
          .replaceAll('PNR-7006199038', 'PNR-4859358988')
          .replaceAll('P1-B5,11', 'P1-RC,B5,47');
      final Reminder? r = extractReminder(body,
          nowMs: DateTime.utc(2026, 6, 10).millisecondsSinceEpoch);
      expect(r?.coach, 'B5');
      expect(r?.seat, '47');
    });

    test('cancellations, insurance, parcel, spends and menus are not journeys', () {
      final int now = DateTime.utc(2026, 12, 10).millisecondsSinceEpoch;
      for (final String body in <String>[
        'PNR 4946525862 ticket cancelled. Amt 200 will be refunded within 3-4 days. Please check your account/instrument from which this tkt was booked.-IRCTC',
        'DEAR CUSTOMER, PNR 7006199038; PA INSURANCE CERTIFICATE/S MAILED; PREMIUM RS. 0.45. FOR POLICY & TO UPDATE NOMINEE VISIT https://irctc.royalsundaram.in',
        'Rs.5.00 debited from your RWallet Account on Jun 11 2026  6:14PM . Available Balance Rs.199.77. Indian Railway',
        'Rs. 560 spent on your credit card xx0098 at REDBUS on 14-Sep-26 (UPI Ref: 625776339938). Not you? Call 080-4832-9999 - slice',
        '1 out of 1 pkgs of PRR No. 1011052042 unloaded at TJ from train no. 16865 on 18-12-2026 5:45. Track your package on https://parcel.indianrail.gov.in',
        'Dear Passenger, You can check on-board food menu options at: https://menurates.irctc.co.in/ IR-CRIS',
        'Unreserved Ticket with Reference ID 4101238756034436 is booked. Please check My Bookings to get ticket details. This message does not provide authorisation to travel.IR-CRIS',
      ]) {
        final Reminder? r = extractReminder(body, nowMs: now, category: 'order');
        expect(r?.kind, isNot('travel'), reason: body);
      }
    });
  });

  group('bills', () {
    test('a promo "bill due soon" and a discount ad are not bills', () {
      final int now = DateTime.utc(2026, 12, 10).millisecondsSinceEpoch;
      expect(
        extractReminder(
          'Bill due soon! Get Flat Rs.25 cashback on credit card bill payment today. '
          'Use code: PACHEES. Valid for limited time. Pay Now: ct3.io/cQsAfx -MobiKwik',
          nowMs: now,
          category: 'promotion',
        ),
        isNull,
      );
      expect(
        extractReminder(
          "FLAT 250 OFF just for you @ BATA! Premium picks won't wait. Last Reminder "
          'to claim yours @ store or bit.ly/4xUGkAU till 25 Aug on bill of 1000. T&C',
          nowMs: now,
        ),
        isNull,
      );
      expect(
        extractReminder(
          'Your credit card bill is due soon! Pay now with MobiKwik and earn Flat '
          'Rs.25 cashback. Use Code: PACHEES. Pay here: ct3.io/eEdNOR -MobiKwik',
          nowMs: now,
        ),
        isNull,
      );
    });

    test('due date is read from the due phrase, not the invoice date', () {
      final int now = DateTime.utc(2026, 6, 11, 5).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(
        'Dear Customer, BSNL Invoice No.STNR27016808476 dtd 03/06/2026 against '
        'Telephone/FTTH No.04362-264267 (A/c no.9040730952) for Rs.471/- is due by '
        '19/06/2026. So, please pay the dues at the earliest. Pls ignore if already paid.',
        nowMs: now,
      );
      expect(r, isNotNull);
      expect(r!.kind, 'bill');
      expect(r.issuer, 'BSNL');
      expect(r.title, 'BSNL payment — ₹471');
      // 19 Jun 2026 09:00 IST = 03:30 UTC.
      expect(r.dueAt, DateTime.utc(2026, 6, 19, 3, 30).millisecondsSinceEpoch);
    });

    test('"today is last day" uses the received IST day as the deadline', () {
      final int now = DateTime.utc(2026, 7, 18, 6).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(
        'Dear BSNL Customer, Today is last day for payment of bill of 470.62/- for '
        'Phone No.04362-264267. Pl pay to avoid disconnection.',
        nowMs: now,
      );
      expect(r?.kind, 'bill');
      // 18 Jul 2026 23:59 IST = 18:29 UTC.
      expect(r?.dueAt, DateTime.utc(2026, 7, 18, 18, 29).millisecondsSinceEpoch);
    });

    test('three relayers of one ICICI bill become one reminder', () async {
      final Store s = await tempStore('dedupe_bill');
      final int now = DateTime.utc(2026, 12, 10).millisecondsSinceEpoch;
      await add(s,
          'ICICI Bank Credit Card XX5005 Statement is sent to vx*********xn@gmail.com. '
          'Total of Rs 4,044.11 or minimum of Rs 210.00 is due by 30-DEC-26.',
          sender: 'JD-ICICIT-S', at: now, id: 'a');
      await add(s,
          'Your credit card bill for ICICI Bank XXXX-5005 has been generated.\n\n'
          'Total amount: INR 4,044.11\nDue date: December 30, 2026\n\nTap on the link to pay',
          sender: 'JX-CREDIN-S', at: now + 1000, id: 'b');
      await add(s,
          '30-Dec-2026 is the last day to pay ICICI Credit card bill of Rs. 4044.11. '
          'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if already paid.',
          sender: 'AX-KOTAKB-S', at: now + 2000, id: 'c');
      final List<Map<String, Object?>> rows = await s.reminders();
      expect(rows, hasLength(1));
      expect(rows.single['title'], 'ICICI Bank payment — ₹4,044');
      expect(rows.single['issuer'], 'icici');
      expect(rows.single['due_at'], DateTime.utc(2026, 12, 30, 3, 30).millisecondsSinceEpoch);
    });

    test('refund alerts are not bills to pay', () {
      final int now = DateTime.utc(2026, 10, 29, 12).millisecondsSinceEpoch;
      expect(
        extractReminder(
          'AMAZON PAY IN E COMMERC refund of Rs 762.41 credited to ICICI Bank Credit '
          'Card XX5005 on 29-OCT-26. Revised total due Rs 0, minimum due Rs .00',
          nowMs: now,
        ),
        isNull,
      );
    });
  });

  group('store travel reminder fields', () {
    test('persist seat/time and fold the same PNR without merging other trips', () async {
      final Store s = await tempStore('travel');
      final int at = DateTime.utc(2026, 12, 3, 14).millisecondsSinceEpoch;
      await add(s, kIrctcChart, sender: 'VM-IRSMSa-G', at: at, id: 'chart');
      await add(
        s,
        kIrctcChart
            .replaceAll('PNR-7006199038', 'PNR-1007461344')
            .replaceAll('P1-B5,11', 'P1-S11,31')
            .replaceAll('Frm TJ to TBM', 'Frm TBM to TJ')
            .replaceAll('Cls:3A', 'Cls:SL')
            .replaceAll('Trn:22676', 'Trn:16865')
            .replaceAll('Dt:04-12-26', 'Dt:05-12-26'),
        sender: 'JX-IRSMSa-S',
        at: at + 1000,
        id: 'chart2',
      );
      final List<Map<String, Object?>> trips =
          await s.reminders(kind: 'travel');
      expect(trips, hasLength(2), reason: 'two PNRs two days apart are two trips');
      final Map<String, Object?> first =
          trips.firstWhere((Map<String, Object?> r) => r['ref_no'] == '7006199038');
      expect(first['coach'], 'B5');
      expect(first['seat'], '11');
      expect(first['vehicle_no'], '22676');
      expect(first['travel_class'], '3A');
      expect(first['from_code'], 'TJ');
      expect(first['to_code'], 'TBM');
      expect(first['due_at'], DateTime.utc(2026, 12, 4, 7, 30).millisecondsSinceEpoch);
    });
  });

  group('failed and declined movements', () {
    test('declined card spend and failed bill payment create no transaction row', () async {
      final Store s = await tempStore('failed');
      final int now = DateTime.now().millisecondsSinceEpoch;
      await add(s,
          'Hi SRI, IDFC FIRST Bank Credit Card bill payment of Rs. 2,000 did not go '
          'through. Try again: https://kotk.in/KOTAKD/IjqEnk T&C -Kotak811',
          sender: 'JD-KOTAKD-S', at: now, id: 'f1');
      await add(s,
          'Transaction of INR 40,856.00 at FLIPKART INTERN on ICICI Bank Credit Card '
          'XX2000 was declined due to insufficient credit limit. Available Credit Limit '
          'is INR 12,000.00',
          sender: 'JX-ICICIT-S', at: now + 1, id: 'f2');
      await add(s,
          'Txn at GYFTR via Kotak Debit Card XX7683 on 31/07/2026 failed due to low '
          'balance in a/c XX1590. Charges apply on declined txns.',
          sender: 'AD-KOTAKB-S', at: now + 2, id: 'f3');
      expect(await s.transactions(), isEmpty);
      expect(await s.db.query('card_payments'), isEmpty);
      expect(((await s.ledgerSummary())['debit'] as num).toDouble(), 0.0);
    });

    test('a failed transfer whose refund was credited still records the refund', () async {
      final Store s = await tempStore('refund');
      await add(s,
          'Transaction of Rs.20.00 to BALKRISHNA KUMAR YAD has failed. Refund has '
          'been credited to your Kotak811 a/c XXXXXX1590-Kotak',
          sender: 'JD-KOTAKD-S', id: 'refund');
      final List<Map<String, Object?>> txs = await s.transactions();
      expect(txs, hasLength(1));
      expect(txs.single['kind'], 'refund');
      expect((txs.single['amount'] as num).toDouble(), 20.0);
    });
  });

  group('deliveries', () {
    test('India Post S10 tracking is kept and a later success marks delivered', () async {
      final int now = DateTime.utc(2026, 6, 16).millisecondsSinceEpoch;
      final Store s = await tempStore('post');
      await add(s,
          'Item: AM003433221IN is out for delivery. Delivery will be attempted by - '
          'PONKALA  P (BEAT_12) - on 2026-06-16 - IndiaPost',
          sender: 'VA-INPOST-G', at: now, id: 'p1');
      await add(s,
          'Delivery attempt for SP_INLAND_PARCEL No: AM003433221IN is Successful on '
          '17-06-2026 12:14:21 - IndiaPost',
          sender: 'VM-INPOST-G', at: now + 86400000, id: 'p2');
      final List<Map<String, Object?>> rows = await s.deliveries();
      expect(rows, hasLength(1), reason: 'one tracking number, latest status');
      expect(rows.single['tracking_id'], 'AM003433221IN');
      expect(rows.single['status'], 'delivered');
    });

    test('a Swiggy delivered food order is not a parcel', () async {
      final Store s = await tempStore('swiggy');
      await add(s,
          'PLEASE SHARE THIS CODE AFTER CHECKING ALL THE ITEMS IN THE DELIVERED ORDER : '
          '1159. Swiggy Order 240587608213394 from A2B - Adyar Ananda Bhavan',
          sender: 'VK-SWIGGY-S', id: 'food');
      expect(await s.db.query('deliveries'), isEmpty);
    });
  });

  group('due overview', () {
    test('sums active bills, separates overdue, ignores old and settled', () {
      final int now = DateTime.utc(2026, 12, 27, 6).millisecondsSinceEpoch;
      const int day = 86400000;
      final DueOverview o = dueOverviewOf(<Map<String, Object?>>[
        <String, Object?>{'status': 'pending', 'due_at': now + 2 * day, 'amount': 100.0},
        <String, Object?>{'status': 'pending', 'due_at': now - 2 * day, 'amount': 50.0},
        <String, Object?>{'status': 'pending', 'due_at': now - 20 * day, 'amount': 300.0},
        <String, Object?>{'status': 'paid', 'due_at': now + day, 'amount': 999.0},
        <String, Object?>{'status': 'pending', 'due_at': now + day, 'amount': null},
      ], nowMs: now);
      expect(o.activeCount, 3);
      expect(o.overdueCount, 1);
      expect(o.totalAmount, 150.0);
      expect(o.overdueAmount, 50.0);
      expect(o.ticketCount, 1);
    });
  });

  group('codes and labels', () {
    test('alphanumeric reference digits and promo codes are not OTPs', () {
      final int now = DateTime.utc(2026, 12, 10).millisecondsSinceEpoch;
      final List<CodeEntity> cibil = extractCodes(
        'Your CIBIL OTP is 608913 (Ref: CIB091036). Please enter OTP on the request '
        'screen to complete the authentication for accessing CIBIL Report (Valid for 180 secs)',
        nowMs: now,
      );
      expect(cibil.map((CodeEntity c) => c.code).toList(), <String>['608913']);
      final List<CodeEntity> promo = extractCodes(
        'Rs500 worth points credited in ur wallet Redeem by 5July on Rs1500 purchase@ '
        'TRENDS FOOTWEAR Use Code TRFWXLCUQR3107 Visit@ https://vil.ltd/TRNDFW/c/JulySL T&C',
        nowMs: now,
        category: 'promotion',
      );
      expect(promo, isEmpty);
    });

    test('INDBNK is Indian Bank and body fallback names SBM/Indian Bank', () {
      expect(bankForSender('AD-INDBNK-T'), 'Indian Bank');
      expect(bankFromBody('SBM BANK (INDIA) account'), 'SBM Bank');
      expect(bankFromBody('debited from Indian Bank'), 'Indian Bank');
    });
  });
}
