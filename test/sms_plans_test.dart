// ignore_for_file: deprecated_member_use

/// Offline plan catalog and PNR confirmation SMS-cost advice.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/core/sms_plans.dart';
import 'package:smsgrid/src/ui/pnr_status.dart';

void main() {
  final PlanCatalog catalog =
      PlanCatalog.fromJsonString(File('assets/plans.json').readAsStringSync());

  Map<String, Object?> msg(
    String sender,
    String body, {
    int receivedAt = 0,
    int id = 1,
  }) =>
      <String, Object?>{
        'id': id,
        'sender': sender,
        'body': body,
        'received_at': receivedAt,
      };

  const String jioRecharge =
      "Congratulations! Your Rs. 3599 recharge is successful. You have "
      "unlocked Jio's 10th Anniversary Offer and are eligible for exciting "
      'partner coupons, 12 x 10GB Data Vouchers, 12 x JioTV vouchers, and '
      'more. Check MyJio for details. T&C apply';
  const String jioDataAlert =
      'Data usage Alert!\n50% of your daily data used as of 31-Dec-26 13:10\n'
      'Jio Number: 8610097064\nDaily Quota: 2.50 GB\n'
      'For data saving tips: http://tiny.jio.com/Savingasm';
  const String jioTamilReminder =
      'உங்கள் Jio எண் 8610097064 பிளான் விரைவில் முடிவடைய உள்ளது. 365 '
      'நாட்களுக்கு அன்லிமிடெட் 5G, வாய்ஸ், 2.5 GB/நாள் டேட்டா மற்றும் '
      'கேன்வா ப்ரோ லைட், ஜியோஹாட்ஸ்டார் மொபைல் உடன் ₹3599 ரீசார்ஜ் '
      'செய்யுங்கள். விதிமுறைகளுக்கு உட்பட்டது. www.jio.com/r/EUx8p4vsG';

  group('bundled plan catalog', () {
    test('holds every fetched plan for Jio, Airtel and Vi', () {
      expect(catalog.plans, hasLength(318));
      expect(catalog.plans.where((PlanCatalogEntry p) => p.provider == 'Jio'),
          hasLength(136));
      expect(catalog.plans.where((PlanCatalogEntry p) => p.provider == 'Airtel'),
          hasLength(57));
      expect(catalog.plans.where((PlanCatalogEntry p) => p.provider == 'Vi'),
          hasLength(125));
      expect(catalog.plans.every((PlanCatalogEntry p) => p.label.isNotEmpty), isTrue);
      expect(catalog.plans.every((PlanCatalogEntry p) => p.price > 0), isTrue);
    });

    test('base plans carry validity and parsed SMS allowances', () {
      for (final String provider in <String>['Jio', 'Airtel', 'Vi']) {
        expect(catalog.basePlansFor(provider), isNotEmpty);
      }
      expect(catalog.basePlansFor('Jio'), hasLength(48));
      expect(catalog.basePlansFor('Airtel'), hasLength(30));
      expect(catalog.basePlansFor('Vi'), hasLength(63));
      for (final PlanCatalogEntry p in catalog.plans) {
        if (!p.basePlan) continue;
        expect(p.validityDays, isNotNull, reason: '${p.label} has no validity');
        if (p.smsFree) {
          expect((p.smsPerDay ?? 0) > 0 || (p.smsTotal ?? 0) > 0, isTrue,
              reason: '${p.label} claims free SMS with no parsed allowance');
        }
      }
    });

    test('known plans carry the right SMS benefit', () {
      PlanCatalogEntry jio3599 = catalog
          .basePlansFor('Jio')
          .firstWhere((PlanCatalogEntry p) => p.price == 3599);
      expect(jio3599.label, 'Jio ₹3599 · 365 days · 2.5 GB/day');
      expect(jio3599.dataPerDayGb, 2.5);
      expect(jio3599.smsPerDay, 100);
      expect(jio3599.hasFreeSms, isTrue);

      PlanCatalogEntry airtel349 = catalog
          .basePlansFor('Airtel')
          .firstWhere((PlanCatalogEntry p) => p.price == 349);
      expect(airtel349.label, 'Airtel ₹349 · 28 days · 2 GB/day');
      expect(airtel349.smsPerDay, 100);

      PlanCatalogEntry vi349 = catalog
          .basePlansFor('Vi')
          .firstWhere((PlanCatalogEntry p) => p.price == 349);
      expect(vi349.label, 'Vi ₹349 · 28 days · 1.5 GB/day');
      expect(vi349.smsPerDay, 100);

      PlanCatalogEntry vi185 = catalog
          .basePlansFor('Vi')
          .firstWhere((PlanCatalogEntry p) => p.price == 185);
      expect(vi185.smsPerDay, isNull);
      expect(vi185.smsTotal, 300);

      PlanCatalogEntry vi234 = catalog
          .basePlansFor('Vi')
          .firstWhere((PlanCatalogEntry p) => p.price == 234);
      expect(vi234.smsFree, isFalse);
      expect(vi234.hasFreeSms, isFalse);

      for (final double gb in <double>[1.5, 2.0, 2.5, 3.0]) {
        final Iterable<PlanCatalogEntry> matching =
            catalog.plans.where((PlanCatalogEntry p) =>
                p.basePlan && p.provider == 'Jio' && p.dataPerDayGb == gb);
        expect(matching.map((PlanCatalogEntry p) => p.smsPerDay).toSet(),
            <int?>{100},
            reason: 'Jio $gb GB/day plans must agree on the daily SMS quota');
      }
    });
  });

  group('carrier and plan detection', () {
    final int now = DateTime(2026, 12, 31, 13, 30).millisecondsSinceEpoch;

    test('owner-style Jio recharge + data alert yields Jio ₹3599 plan', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('JT-JioPay-S', jioDataAlert, receivedAt: now - 3600000, id: 1),
          msg('JK-JIOSVC-S', jioRecharge, receivedAt: now - 2 * 86400000, id: 2),
          msg('JX-620014-P', jioTamilReminder,
              receivedAt: now - 86400000, id: 3),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Jio');
      expect(advice.planLabel, 'Jio ₹3599 · 365 days · 2.5 GB/day');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.smsPerDay, 100);
      expect(advice.smsTotal, isNull);
      expect(advice.evidence, SmsPlanEvidence.recharge);
      expect(advice.planConfirmed, isTrue);
      expect(advice.headline, 'Free SMS within India');
      expect(advice.summary,
          'You have Jio and your current plan supports free SMS within India.');
      expect(advice.allowanceSentence,
          'Includes 100 free SMS per day within India.');
      expect(advice.sourceNote,
          'Based on your Jio recharge messages on this phone.');
      expect(advice.rememberKey,
          'free:Jio:Jio ₹3599 · 365 days · 2.5 GB/day:100:0');
    });

    test('Jio daily data quota alone identifies the 2.5 GB/day SMS benefit', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('JT-JioPay-S', jioDataAlert, receivedAt: now - 3600000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Jio');
      expect(advice.planLabel, 'Jio 2.5 GB/day plan');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.smsPerDay, 100);
      expect(advice.evidence, SmsPlanEvidence.quota);
      expect(advice.planConfirmed, isFalse);
      expect(advice.sourceNote,
          'Based on your Jio daily data alerts on this phone.');
    });

    test('Jio plan-expiry reminder alone identifies the suggested plan', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('JX-620014-P', jioTamilReminder, receivedAt: now - 86400000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Jio');
      expect(advice.planLabel, 'Jio ₹3599 · 365 days · 2.5 GB/day');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.evidence, SmsPlanEvidence.planReminder);
    });

    test('Airtel recharge identifies Airtel ₹349 and 100 SMS/day', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'AD-AIRTEL-S',
            'Thank you for recharging with Airtel. Your recharge of Rs.349 is '
                'successful. Your plan is now active.',
            receivedAt: now - 3600000,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.planLabel, 'Airtel ₹349 · 28 days · 2 GB/day');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.smsPerDay, 100);
    });

    test('Vi recharge identifies Vi ₹349 and 100 SMS/day', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'VK-VILOTP-S',
            'Recharge of Rs. 349 for Vi number 9876543210 is successful.',
            receivedAt: now - 3600000,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Vi');
      expect(advice.planLabel, 'Vi ₹349 · 28 days · 1.5 GB/day');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.smsPerDay, 100);
    });

    test('a plan with a total SMS bundle is reported as total, not per day', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('VK-VILOTP-S', 'Your Vi recharge of Rs.185 is successful.',
              receivedAt: now - 3600000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Vi');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.smsPerDay, isNull);
      expect(advice.smsTotal, 300);
      expect(advice.allowanceSentence,
          'Includes 300 free SMS within India.');
    });

    test('a plan with no outgoing SMS falls back to standard charges', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('VK-VILOTP-S', 'Your Vi recharge of Rs.234 is successful.',
              receivedAt: now - 3600000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Vi');
      expect(advice.planLabel, isNotNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.headline, 'Standard SMS charges apply.');
      expect(advice.summary, 'Your current plan does not include free SMS.');
    });

    test('an unusual successful-recharge wording still finds the amount', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'AD-AIRTEL-S',
            'Recharge successful! Rs. 349 credited to your Airtel number '
                '9876543210.',
            receivedAt: now - 3600000,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.planLabel, 'Airtel ₹349 · 28 days · 2 GB/day');
      expect(advice.hasFreeSms, isTrue);
    });

    test('a data-pack wording is not mistaken for a base plan recharge', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'AD-AIRTEL-S',
            'Your Rs 349 data pack recharge is successful. Your plan is active.',
            receivedAt: now - 3600000,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.planLabel, isNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.evidence, SmsPlanEvidence.carrier);
    });

    test('an expired newest recharge does not resurrect an older plan', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('JK-JIOSVC-S', 'Your recharge of Rs 349 is successful.',
              receivedAt: now - 40 * 86400000, id: 2),
          msg('JK-JIOSVC-S', 'Your Rs. 3599 recharge is successful.',
              receivedAt: now - 60 * 86400000, id: 1),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Jio');
      expect(advice.planLabel, isNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.evidence, SmsPlanEvidence.carrier);
    });

    test('a newer data add-on does not hide the older active base plan', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'AD-AIRTEL-S',
            'Recharge of Rs 99 is successful for Airtel number 9876543210.',
            receivedAt: now - 86400000,
            id: 2,
          ),
          msg(
            'AD-AIRTEL-S',
            'Your recharge of Rs 349 is successful.',
            receivedAt: now - 20 * 86400000,
            id: 1,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.planLabel, 'Airtel ₹349 · 28 days · 2 GB/day');
      expect(advice.hasFreeSms, isTrue);
      expect(advice.evidence, SmsPlanEvidence.recharge);
    });

    test('an expired recharge is not treated as the current plan', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('AD-AIRTEL-S', 'Your recharge of Rs 349 is successful.',
              receivedAt: now - 40 * 86400000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.planLabel, isNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.evidence, SmsPlanEvidence.carrier);
      expect(advice.headline, 'Standard SMS charges apply.');
      expect(advice.summary,
          'You have Airtel, but your current plan could not be identified from SMS.');
    });

    test('stale quota alerts are ignored', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('JT-JioPay-S', jioDataAlert, receivedAt: now - 60 * 86400000),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Jio');
      expect(advice.planLabel, isNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.evidence, SmsPlanEvidence.carrier);
    });

    test('nothing known falls back to standard SMS charges', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: const <Map<String, Object?>>[],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, isNull);
      expect(advice.planLabel, isNull);
      expect(advice.hasFreeSms, isFalse);
      expect(advice.headline, 'Standard SMS charges apply.');
      expect(advice.summary,
          'Sending one SMS to 139 may be charged on your mobile account.');
      expect(advice.sourceNote, isEmpty);
      expect(advice.rememberKey, 'paid:unknown::0:0');
    });

    test('a JioHotstar payment message is not read as the Jio carrier', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg(
            'JD-SLCBNK-S',
            'Successfully paid Rs. 218.91 from slice credit card xx0098 to Jio '
                'hotstar on 15-Nov-26 via UPI AutoPay.',
            receivedAt: now - 3600000,
          ),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, isNull);
      expect(advice.evidence, SmsPlanEvidence.none);
    });

    test('dual-SIM messages add a default-SIM caution', () {
      final SmsPlanAdvice advice = advisePnrSms(
        rows: <Map<String, Object?>>[
          msg('AD-AIRTEL-S', 'Your recharge of Rs 349 is successful.',
              receivedAt: now - 3600000, id: 2),
          msg('JT-JioPay-S', jioDataAlert, receivedAt: now - 7200000, id: 1),
        ],
        catalog: catalog,
        nowMs: now,
      );
      expect(advice.provider, 'Airtel');
      expect(advice.carriersSeen, <String>['Airtel', 'Jio']);
      expect(advice.sourceNote, contains('default SMS SIM'));
    });

    test('remembered confirmation is tied to the exact advice state', () {
      const SmsPlanAdvice free = SmsPlanAdvice(
        provider: 'Jio',
        planLabel: 'Jio ₹3599 · 365 days · 2.5 GB/day',
        freeSms: true,
        smsPerDay: 100,
      );
      const SmsPlanAdvice paid = SmsPlanAdvice(provider: 'Jio');
      expect(
        pnrConfirmRemembered(
          savedChoice: '1',
          savedState: free.rememberKey,
          advice: free,
        ),
        isTrue,
      );
      expect(
        pnrConfirmRemembered(
          savedChoice: '1',
          savedState: free.rememberKey,
          advice: paid,
        ),
        isFalse,
      );
      expect(
        pnrConfirmRemembered(savedChoice: null, savedState: null, advice: free),
        isFalse,
      );
      expect(
        pnrConfirmRemembered(savedChoice: '1', savedState: '', advice: free),
        isFalse,
      );
    });
  });

  group('PNR confirmation dialog', () {
    testWidgets('shows free SMS, the plan name and remembers the choice', (
      WidgetTester tester,
    ) async {
      const SmsPlanAdvice advice = SmsPlanAdvice(
        provider: 'Jio',
        planLabel: 'Jio ₹3599 · 365 days · 2.5 GB/day',
        freeSms: true,
        smsPerDay: 100,
        evidence: SmsPlanEvidence.recharge,
        planConfirmed: true,
      );
      PnrStatusConfirmResult? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => TextButton(
                onPressed: () async {
                  result = await showDialog<PnrStatusConfirmResult>(
                    context: context,
                    builder: (BuildContext ctx) =>
                        const PnrStatusConfirmDialog(advice: advice),
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      expect(find.text('Free SMS within India'), findsOneWidget);
      expect(
        find.text(
          'You have Jio and your current plan supports free SMS within India.',
        ),
        findsOneWidget,
      );
      expect(find.text('Jio ₹3599'), findsOneWidget);
      expect(find.text('365 days · 2.5 GB/day'), findsOneWidget);
      expect(find.text('Includes 100 free SMS per day within India.'),
          findsOneWidget);
      expect(find.text('Standard SMS charges apply.'), findsNothing);

      await tester.tap(find.text('Remember my choice'));
      await tester.pump();
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(result, isNotNull);
      expect(result!.send, isTrue);
      expect(result!.remember, isTrue);
    });

    testWidgets('shows standard SMS charges when no free plan is known', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: PnrStatusConfirmDialog(advice: SmsPlanAdvice.unknown()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Standard SMS charges apply.'), findsOneWidget);
      expect(
        find.text('Sending one SMS to 139 may be charged on your mobile account.'),
        findsOneWidget,
      );
      expect(find.text('Free SMS within India'), findsNothing);
      expect(find.text('Send'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
    });
  });
}
