/// Regression tests for the owner's full-corpus audit (3,267 messages):
/// IRCTC seat/time, reminder dedupe, failed movements, deliveries, OTP noise
/// and bank labels.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;

import 'package:smsgrid/src/core/bank_names.dart';
import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/core/rail_stations.dart';
import 'package:smsgrid/src/ui/format.dart';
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
      expect(r.boardingPoint, 'TJ');
      expect(r.chartStatus, 'Chart Prepared');
      // 04 Dec 2026 13:00 IST == 07:30 UTC.
      expect(r.dueAt, DateTime.utc(2026, 12, 4, 7, 30).millisecondsSinceEpoch);
      expect(r.issuer, 'pnr:7006199038');
    });

    test('compact IRCTC booking SMS yields class, coach, seat, route and boarding', () {
      const String body =
          'PNR:5013063932,TRN:16866,DOJ:29-12-26,SL,TJ-MS,DP:21:50,'
          'Boarding at TJ only,\n'
          'SRI ARAVINDAN V,S4 1,\n'
          'Fare:345,C Fee:11.8+PG.This rail travel is insured.\n'
          '-IRCTC';
      final int now = DateTime.utc(2026, 12, 28, 10).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(body, nowMs: now);
      expect(r, isNotNull);
      expect(r!.kind, 'travel');
      expect(r.title, 'IRCTC · PNR 5013063932');
      expect(r.pnr, '5013063932');
      expect(r.trainNo, '16866');
      expect(r.travelClass, 'SL');
      expect(r.coach, 'S4');
      expect(r.seat, '1');
      expect(r.fromStation, 'TJ');
      expect(r.toStation, 'MS');
      expect(r.boardingPoint, 'TJ');
      // 29 Dec 2026 21:50 IST == 16:20 UTC.
      expect(r.dueAt, DateTime.utc(2026, 12, 29, 16, 20).millisecondsSinceEpoch);
    });

    test('read every ticket detail: berth, train name, status, boarding, chart', () {
      final int now = DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(
        'PNR 4512879032 Confirmed. Train 12627 KARNATAKA EXP, SBC to NDLS, '
        '25-Dec-2026 19:20, Class 3A, Coach S3, Seat/Berth: 42 (Lower), '
        'Boarding Point: SBC, Chart Not Prepared. Happy journey!',
        nowMs: now,
      );
      expect(r, isNotNull);
      expect(r!.kind, 'travel');
      expect(r.trainNo, '12627');
      expect(r.trainName, 'KARNATAKA EXP');
      expect(r.travelClass, '3A');
      expect(r.coach, 'S3');
      expect(r.seat, '42');
      expect(r.berth, 'Lower');
      expect(r.boardingPoint, 'SBC');
      expect(r.chartStatus, 'Chart Not Prepared');
      expect(r.ticketStatus, 'Confirmed');
      expect(r.fromStation, 'SBC');
      expect(r.toStation, 'NDLS');
      expect(r.dueAt, DateTime.utc(2026, 12, 25, 13, 50).millisecondsSinceEpoch);
    });

    test('RAC and waitlist rows keep their status without inventing a seat', () {
      final int now = DateTime.utc(2026, 5, 1, 10).millisecondsSinceEpoch;
      final Reminder? rac = extractReminder(
        'PNR-4859358988\nTrn:22676\nDt:11-06-26 Dep.Time-13:00 Hrs.\n'
        'Frm TJ to TBM\nCls:3A\nP1-RC,B5,47\n'
        'Boarding allowed from TJ only\nChart Prepared',
        nowMs: now,
      );
      expect(rac!.ticketStatus, 'RAC');
      expect(rac.coach, 'B5');
      expect(rac.seat, '47');
      expect(rac.boardingPoint, 'TJ');
      expect(rac.chartStatus, 'Chart Prepared');

      final Reminder? wl = extractReminder(
        'PNR-4337964380\nTrn:22676\nDt:16-05-26 Dep.Time-13:00 Hrs.\n'
        'Frm TJ to TBM\nCls:SL\nP1-WL,8\nChart Prepared',
        nowMs: now,
      );
      expect(wl!.ticketStatus, 'WL 8');
      expect(wl.coach, isNull);
      expect(wl.seat, isNull);
      expect(wl.travelClass, 'SL');
      expect(wl.chartStatus, 'Chart Prepared');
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
        'boarding_point': 'TJ',
        'chart_status': 'Chart Prepared',
        'ref_no': '7006199038',
      };
      final String line = reminderFactLine(row);
      expect(line, contains('departs 4 Dec 2026, 1:00 PM'));
      expect(line, contains('Coach B5 · Seat 11'));
      expect(line, contains('Train 22676'));
      expect(line, contains('Class 3A'));
      expect(line, contains('Board Thanjavur'));
      expect(line, contains('Thanjavur → Tambaram'));
      expect(line, contains('Chart Prepared'));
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

  group('full-corpus accuracy audit', () {
    test('INDBNK is labelled Indian Bank in the ruleset, never IndusInd', () {
      final List<String> ind = engine.senders
          .where((Rule r) => r.pattern.hasMatch('AD-INDBNK'))
          .map((Rule r) => r.name ?? '')
          .toList();
      expect(ind, contains('Indian Bank'));
      expect(ind, isNot(contains('IndusInd Bank')));
      final Classification c = engine.classify(
        'BV-INDBNK-S',
        'A/c *3202 debited Rs. 5500.00 on 03-06-26 to V P Visakan. UPI:207622997100 - Indian Bank',
      );
      expect(c.category, 'transaction');
      expect(c.reason, isNot(contains('IndusInd')));
    });

    test('-P headers are promotions even when the body mentions a card or a loan', () {
      expect(
        engine.classify(
          'AX-ICICIS-P',
          'Get a Personal Loan on your ICICI Bank Credit Card XX5005 with quick '
          'approvals and zero paperwork. Give a missed call on 08045936070. T&Cs apply.',
        ).category,
        'promotion',
      );
      expect(
        engine.classify(
          'JD-RBLCRD-P',
          'Need a little extra for month-end expenses? Get instant funds on your RBL '
          'Bank Credit Card ending with (xx28) Apply now https://re.cx/RBLCRD/6ENrfK2 .',
        ).category,
        'promotion',
      );
      expect(
        engine.classify(
          'JK-BARBEQ-P',
          'Dum-E-Karam: Andhra & Hyderabadi feast by Celebrity Chef Manikandan at '
          'Barbeque Nation, Porur Chennai. 17-21 June.',
        ).category,
        'promotion',
      );
    });

    test('service alerts from JioPay, BSNL and IRCTC are not spam', () {
      expect(
        engine.classify(
          'JT-JioPay-S',
          'Data usage Alert! 50% of your daily data used as of 03-Jun-26 15:10 Jio '
          'Number: 8610097064 Daily Quota: 2.50 GB For data saving tips visit https://jio.com',
        ).category,
        'transaction',
      );
      expect(
        engine.classify(
          'JT-JIOPAY-S',
          'டேட்டா பயன்பாடு எச்சரிக்கை! 50% தினசரி டேட்டா 03-Jun-26 15:10 வரை பயன்படுத்தியது! '
          'Jio எண்: 8610097064',
        ).category,
        'transaction',
      );
      expect(
        engine.classify(
          'BA-BSNLSD-S',
          'Dear BSNL Customer, The services to your telephone no. 04362-264267 have '
          'been restored on 24-Jul-2026 . Assuring you the best of our services at all times!!!. '
          'For any queries please contact BSNL Call Center.',
        ).category,
        'transaction',
      );
      expect(
        engine.classify(
          'JM-IRSMSA-S',
          'Dear Passenger, You can check on-board food menu options at: '
          'https://menurates.irctc.co.in/ IR-CRIS',
        ).category,
        isNot('spam'),
      );
    });

    test('courier OTP is an order, Gate margin alert a transaction, smishing KYC spam', () {
      expect(
        engine.classify(
          'JK-DLHVRY-S',
          'To DELIVER Organic Honey 500gm | Nmr Tes from Poptech Growth Private '
          'Limited (AWB 31109338860322), share OTP 1332. Track@ https://www.delhivery.com/',
        ).category,
        'order',
      );
      expect(
        engine.classify(
          '59039465',
          '[Gate] The Maintenance Margin Level of your TIAUSDT contract has fallen to '
          '184.75%. Once it falls to 100% or below, liquidation will be triggered. '
          'We recommend that you add funds or reduce your position.',
        ).category,
        'transaction',
      );
      expect(
        engine.classify(
          '57575711',
          'Some of your account features are blocked. Log in to your account to complete your KYC.',
        ).category,
        'spam',
      );
    });

    test('zero-width joiner in a slice amount keeps the full thousands', () {
      final Entities e = extract(
        'You transferred Rs. 2,\u200C000 from Store to slice xx1547 savings '
        'successfully. For queries, call 080-4832-9999 - slice',
        category: 'transaction',
        nowMs: DateTime.utc(2026, 8, 1).millisecondsSinceEpoch,
        sender: 'JK-SLCBNK-S',
      );
      final Transaction t = e.transaction!;
      expect(t.amount, 2000.0);
      expect(t.kind, 'transfer');
      expect(t.direction, 'credit');
      expect(t.cashFlow, isFalse,
          reason: 'moving between slice pockets is not new money or spending');
      expect(t.category, 'transfer');
    });

    test('fuel purchase keeps the purchase amount when closing balance is equal', () {
      final Entities e = extract(
        'Your SmartDrive A/C# CU3009089177 made purchase of Rs.1000.00/- '
        '(Qty 9.25 in Lits of MS (BS VI)) fuelled @Rs108.12 thru Card# CA3009085561 '
        'in Veh#  on 29/11/26 Time 07:18 at BPCL RO SENGIPATTI PETROLEUM CEN '
        '(0000160071) SENGIPATTI. Txn ID is TXN100219059673. CMS Wallet Closing Balance Rs.1000.00',
        category: 'transaction',
        nowMs: DateTime.utc(2026, 12, 1).millisecondsSinceEpoch,
        sender: 'JD-BPCLIN-S',
      );
      final Transaction t = e.transaction!;
      expect(t.amount, 1000.0);
      expect(t.balance, 1000.0);
      expect(t.merchant, 'Bpcl Ro Sengipatti');
    });

    test('cooling-period notice and revoked UPI mandate are not movements', () {
      final int now = DateTime.utc(2026, 8, 10).millisecondsSinceEpoch;
      expect(
        extract(
          'Dear Customer, a cooling period limit of Rs. 5,000 is applicable for the '
          'first 24 hours. A UPI PIN is used for making payments and money gets deducted '
          'if the UPI PIN is used. Never share UPI PIN - YES BANK',
          category: 'transaction',
          nowMs: now,
          sender: 'JK-YESBNK-S',
        ).transaction,
        isNull,
      );
      expect(
        extract(
          'Your UPI-Mandate is successfully revoked towards Google for scheduled payment '
          'of Rs.7500.00. Funds will be unblocked from Kotak Bank a/c no. XXXXXXXX1590.',
          category: 'transaction',
          nowMs: now,
          sender: 'JM-KOTAKB-S',
        ).transaction,
        isNull,
      );
    });

    test('a reversed card transaction is a refund, not another card payment', () {
      final Entities e = extract(
        'Transaction of USD 1 | Rs. 96.53 at PAYPAL 4029357733 SG has been reversed '
        'to your credit card xx0098 - slice',
        category: 'transaction',
        nowMs: DateTime.utc(2026, 7, 25).millisecondsSinceEpoch,
        sender: 'AD-SLCBNK-S',
      );
      final Transaction t = e.transaction!;
      expect(t.kind, 'refund');
      expect(t.amount, 96.53);
      expect(t.category, 'income');
    });

    test('a card purchase at an unknown shop is not categorised as a transfer', () {
      final Entities e = extract(
        'Rs. 250 spent on your credit card xx0098 at Jothi lining industries on '
        '23-Jul-26 (UPI Ref: 620401042004). Not you? Call 080-4832-9999 - slice',
        category: 'transaction',
        nowMs: DateTime.utc(2026, 7, 23).millisecondsSinceEpoch,
        sender: 'VM-SLCBNK-S',
      );
      final Transaction t = e.transaction!;
      expect(t.kind, 'spend');
      expect(t.instrument, 'credit_card');
      expect(t.category, isNot('transfer'));
    });

    test('BSNL bill without a rupee sign keeps its amount', () {
      final Reminder? r = extractReminder(
        'Dear BSNL Customer, Your bill of 470.80/- for A/c No.9040730952 Phone '
        'No.04362-264267 is due by 19-Jun-26. click: https://wsc.cdr.bsnl.co.in '
        'Please ignore if paid.',
        nowMs: DateTime.utc(2026, 6, 3).millisecondsSinceEpoch,
      );
      expect(r, isNotNull);
      expect(r!.kind, 'bill');
      expect(r.amount, 470.8);
      expect(r.issuer, 'BSNL');
      expect(r.title, contains('₹471'));
      expect(r.dueAt, DateTime.utc(2026, 6, 19, 3, 30).millisecondsSinceEpoch);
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

  group('railway station names', () {
    test('common Indian station codes resolve to readable city/station names', () {
      expect(railStationName('TJ'), 'Thanjavur');
      expect(railStationName('MS'), 'Chennai Egmore');
      expect(railStationName('TBM'), 'Tambaram');
      expect(railStationName('SBC'), 'Bangalore City Jn');
      expect(railStationName('NDLS'), 'New Delhi');
      expect(railStationName('MAS'), 'Chennai Central');
      expect(railStationName(' tj '), 'Thanjavur',
          reason: 'lookup trims and uppercases codes');
      expect(railStationName('QZXQ'), 'QZXQ',
          reason: 'unknown codes stay visible rather than becoming blank');
      expect(railStationName(null), '');
      expect(kRailStations.length, 10730,
          reason: 'every real station code from the dataset is bundled');
      expect(kRailStations.keys.where((String k) => k.startsWith('XX-') || k.startsWith('YY-')),
          isEmpty);
    });

    test('small and one-letter station codes are covered, not only big cities', () {
      expect(railStationName('OKHA'), 'Okha');
      expect(railStationName('AJNI'), 'Ajni');
      expect(railStationName('BHUJ'), 'Bhuj');
      expect(railStationName('BEAS'), 'Beas');
      expect(railStationName('PURI'), 'Puri');
      expect(railStationName('REWA'), 'Rewa');
      expect(railStationName('DURG'), 'Durg');
      expect(railStationName('SION'), 'Sion');
      expect(railStationName('DIVA'), 'Diva');
      expect(railStationName('VAPI'), 'Vapi');
      expect(railStationName('R'), 'Raipur Junction');
      expect(railStationName('G'), 'Gondia Junction');
      expect(railStationName('J'), 'Jalna');
      expect(railStationName('S'), 'Shrirangapatna');
      expect(railStationName('D'), 'Deula');
    });

    test('compact IRCTC route with a one-letter origin resolves both station names', () {
      final int now = DateTime.utc(2026, 12, 28, 10).millisecondsSinceEpoch;
      final Reminder? r = extractReminder(
        'PNR:5013063933,TRN:18239,DOJ:29-12-26,SL,R-BSP,DP:21:50,'
        'Boarding at R only,\nSRI ARAVINDAN V,S4 1,\nFare:345 -IRCTC',
        nowMs: now,
      );
      expect(r, isNotNull);
      expect(r!.fromStation, 'R');
      expect(r.toStation, 'BSP');
      expect(r.boardingPoint, 'R');
      expect(railStationName(r.fromStation), 'Raipur Junction');
      expect(railStationName(r.toStation), isNot('BSP'));
    });

    test('ticket facts use station names instead of bare codes', () {
      final List<String> bits = travelDetailBits(<String, Object?>{
        'travel_class': 'SL',
        'coach': 'S4',
        'seat': '1',
        'boarding_point': 'TJ',
        'vehicle_no': '16866',
        'from_code': 'TJ',
        'to_code': 'MS',
      });
      expect(bits, contains('Class SL'));
      expect(bits, contains('Coach S4 · Seat 1'));
      expect(bits, contains('Board Thanjavur'));
      expect(bits, contains('Train 16866'));
      expect(bits, contains('Thanjavur → Chennai Egmore'));
    });
  });

  group('schema 16 upgrade', () {
    test('rewrites old slice amounts and refills a BSNL reminder amount on reopen', () async {
      final Directory dir = await Directory.systemTemp.createTemp('cf_v16');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/t.db';
      final Store s = await Store.open(path: path);
      final int now = DateTime.utc(2026, 8, 1).millisecondsSinceEpoch;
      await add(s,
          'You transferred Rs. 2,\u200C000 from Store to slice xx1547 savings '
          'successfully. For queries, call 080-4832-9999 - slice',
          sender: 'JK-SLCBNK-S', id: 'slice_internal', at: now);
      // Put back the row an older parser wrote: ₹2, debit spend.
      await s.db.update(
        'transactions',
        <String, Object?>{
          'amount': 2.0,
          'direction': 'debit',
          'kind': 'spend',
          'category': 'other',
          'cash_flow': 0,
        },
        where: 'message_id = (SELECT id FROM messages WHERE external_id = ?)',
        whereArgs: <Object?>['slice_internal'],
      );

      final int bsnlAt = DateTime.utc(2026, 6, 3).millisecondsSinceEpoch;
      await add(s,
          'Dear BSNL Customer, Your bill of 470.80/- for A/c No.9040730952 Phone '
          'No.04362-264267 is due by 19-Jun-26. click: https://wsc.cdr.bsnl.co.in '
          'Please ignore if paid.',
          sender: 'VA-BSNLSD-S', id: 'bsnl_jun', at: bsnlAt);
      await s.db.update(
        'reminders',
        <String, Object?>{'amount': null, 'title': 'BSNL payment'},
        where: 'message_id = (SELECT id FROM messages WHERE external_id = ?)',
        whereArgs: <Object?>['bsnl_jun'],
      );
      // Simulate a database created by the previous release.
      await s.db.execute('PRAGMA user_version = 15');
      await s.close();

      final Store upgraded = await Store.open(path: path);
      addTearDown(upgraded.close);
      expect(await upgraded.db.getVersion(), kSchemaVersion);
      final Map<String, Object?> tx = (await upgraded.db.rawQuery('''
        SELECT t.* FROM transactions t JOIN messages m ON m.id = t.message_id
         WHERE m.external_id = 'slice_internal'
      ''')).single;
      expect((tx['amount'] as num).toDouble(), 2000.0);
      expect(tx['direction'], 'credit');
      expect(tx['kind'], 'transfer');
      expect(tx['category'], 'transfer');
      expect(tx['cash_flow'], 0);
      final Map<String, Object?> rem = (await upgraded.db.rawQuery('''
        SELECT r.* FROM reminders r JOIN messages m ON m.id = r.message_id
         WHERE m.external_id = 'bsnl_jun'
      ''')).single;
      expect((rem['amount'] as num).toDouble(), 470.8);
      expect(rem['title'], 'BSNL payment — ₹471');
    });
  });

  group('schema 18 upgrade', () {
    test('adds ticket detail columns and backfills stored IRCTC reminders', () async {
      final Directory dir = await Directory.systemTemp.createTemp('cf_v18');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/t.db';
      final Store s = await Store.open(path: path);
      final int now = DateTime.utc(2026, 12, 3, 10).millisecondsSinceEpoch;
      await add(s, kIrctcChart, sender: 'VM-IRSMSa-G', id: 'irctc_v19', at: now);
      // Put the reminder back into the v18 shape: no detail columns, and the
      // old row had no boarding/chart/berth data.
      for (final String col in <String>[
        'boarding_point',
        'chart_status',
        'berth',
        'train_name',
        'ticket_status',
      ]) {
        await s.db.execute('ALTER TABLE reminders DROP COLUMN $col');
      }
      await s.db.execute('PRAGMA user_version = 18');
      await s.close();

      final Store upgraded = await Store.open(path: path);
      addTearDown(upgraded.close);
      expect(await upgraded.db.getVersion(), kSchemaVersion);
      final Map<String, Object?> rem = (await upgraded.db.rawQuery('''
        SELECT r.* FROM reminders r JOIN messages m ON m.id = r.message_id
         WHERE m.external_id = 'irctc_v19'
      ''')).single;
      expect(rem['boarding_point'], 'TJ');
      expect(rem['chart_status'], 'Chart Prepared');
      expect(rem['ticket_status'], isNull);
      expect(rem['berth'], isNull);
      expect(rem['travel_class'], '3A');
      expect(rem['coach'], 'B5');
      expect(rem['seat'], '11');
    });
  });

  group('schema 19 upgrade', () {
    test('reparses compact IRCTC reminder so class, seat and route fill in', () async {
      final Directory dir = await Directory.systemTemp.createTemp('cf_v19');
      addTearDown(() => dir.delete(recursive: true));
      final String path = '${dir.path}/t.db';
      final Store s = await Store.open(path: path);
      final int now = DateTime.utc(2026, 12, 28, 10).millisecondsSinceEpoch;
      await add(
        s,
        'PNR:5013063932,TRN:16866,DOJ:29-12-26,SL,TJ-MS,DP:21:50,'
        'Boarding at TJ only,\n'
        'SRI ARAVINDAN V,S4 1,\n'
        'Fare:345,C Fee:11.8+PG.This rail travel is insured.\n'
        '-IRCTC',
        sender: 'VM-IRSMSa-G',
        id: 'compact_v20',
        at: now,
      );
      // Simulate the row written by the 1.26.0 parser, which stored the PNR,
      // train, date and boarding point but missed the compact class/seat/route.
      await s.db.update(
        'reminders',
        <String, Object?>{
          'travel_class': null,
          'coach': null,
          'seat': null,
          'from_code': null,
          'to_code': null,
        },
        where: 'message_id = (SELECT id FROM messages WHERE external_id = ?)',
        whereArgs: <Object?>['compact_v20'],
      );
      await s.db.execute('PRAGMA user_version = 19');
      await s.close();

      final Store upgraded = await Store.open(path: path);
      addTearDown(upgraded.close);
      expect(await upgraded.db.getVersion(), kSchemaVersion);
      final Map<String, Object?> rem = (await upgraded.db.rawQuery('''
        SELECT r.* FROM reminders r JOIN messages m ON m.id = r.message_id
         WHERE m.external_id = 'compact_v20'
      ''')).single;
      expect(rem['travel_class'], 'SL');
      expect(rem['coach'], 'S4');
      expect(rem['seat'], '1');
      expect(rem['from_code'], 'TJ');
      expect(rem['to_code'], 'MS');
      expect(rem['boarding_point'], 'TJ');
    });
  });
}
