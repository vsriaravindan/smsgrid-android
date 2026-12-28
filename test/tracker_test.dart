/// Pure Tracker logic: subscription detection, payday, safe-to-spend, trip alarms.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/tracker.dart';

int _at(int y, int m, int d, [int h = 10]) =>
    DateTime(y, m, d, h).millisecondsSinceEpoch;

Map<String, Object?> _spend(String merchant, double amount, int at,
        {String category = 'entertainment', int? messageId}) =>
    <String, Object?>{
      'merchant': merchant,
      'amount': amount,
      'occurred_at': at,
      'category': category,
      'message_id_ref': messageId,
    };

void main() {
  group('detectSubscriptions', () {
    final int now = _at(2026, 12, 28);

    test('three consistent monthly charges make a monthly subscription', () {
      final List<Subscription> subs = detectSubscriptions(
        <Map<String, Object?>>[
          _spend('Netflix', 649, _at(2026, 10, 26), messageId: 1),
          _spend('Netflix', 649, _at(2026, 11, 25), messageId: 2),
          _spend('Netflix', 649, _at(2026, 12, 25), messageId: 3),
        ],
        nowMs: now,
      );
      expect(subs, hasLength(1));
      final Subscription s = subs.single;
      expect(s.key, 'netflix');
      expect(s.amount, 649);
      expect(s.cycle, BillingCycle.monthly);
      expect(s.count, 3);
      expect(s.nextAt, closeTo(_at(2027, 1, 24), 2 * kTrackerDayMs));
      expect(s.monthlyEquivalent, closeTo(649, 0.01));
      expect(s.messageId, 3);
    });

    test('same merchant with different amounts is not a subscription', () {
      expect(
        detectSubscriptions(<Map<String, Object?>>[
          _spend('Amazon', 499, _at(2026, 10, 20)),
          _spend('Amazon', 899, _at(2026, 11, 20)),
          _spend('Amazon', 1299, _at(2026, 12, 20)),
        ], nowMs: now),
        isEmpty,
      );
    });

    test('a yearly premium is detected with its monthly equivalent', () {
      final List<Subscription> subs = detectSubscriptions(
        <Map<String, Object?>>[
          _spend('LIC Premium', 12000, _at(2025, 12, 1), category: 'insurance'),
          _spend('LIC Premium', 12000, _at(2026, 12, 1), category: 'insurance'),
        ],
        nowMs: now,
      );
      expect(subs, hasLength(1));
      expect(subs.single.cycle, BillingCycle.yearly);
      expect(subs.single.monthlyEquivalent, closeTo(1000, 0.01));
    });

    test('duplicate same-day alerts collapse instead of faking a cycle', () {
      final List<Subscription> subs = detectSubscriptions(
        <Map<String, Object?>>[
          _spend('Spotify', 119, _at(2026, 11, 28)),
          _spend('Spotify', 119, _at(2026, 11, 28, 11)),
          _spend('Spotify', 119, _at(2026, 12, 28)),
        ],
        nowMs: now,
      );
      expect(subs, hasLength(1));
      expect(subs.single.count, 2);
    });

    test('ignored merchants are removed', () {
      expect(
        detectSubscriptions(
          <Map<String, Object?>>[
            _spend('Netflix', 649, _at(2026, 11, 25)),
            _spend('Netflix', 649, _at(2026, 12, 25)),
          ],
          nowMs: now,
          ignored: <String>{'netflix'},
        ),
        isEmpty,
      );
    });

    test('a subscription whose expected charge is long past is dropped', () {
      expect(
        detectSubscriptions(<Map<String, Object?>>[
          _spend('Old Gym', 1000, _at(2026, 8, 1)),
          _spend('Old Gym', 1000, _at(2026, 9, 1)),
        ], nowMs: now),
        isEmpty,
      );
    });
  });

  group('detectPayday', () {
    test('two salary credits on the 1st put payday on the next 1st', () {
      final Payday p = detectPayday(
        <Map<String, Object?>>[
          <String, Object?>{'amount': 50000, 'occurred_at': _at(2026, 11, 1, 9), 'body': 'Salary credited by NEFT'},
          <String, Object?>{'amount': 50000, 'occurred_at': _at(2026, 12, 1, 9), 'body': 'salary credited by NEFT'},
          <String, Object?>{'amount': 500, 'occurred_at': _at(2026, 12, 10, 9), 'body': 'cashback credited'},
        ],
        nowMs: _at(2026, 12, 28),
      );
      expect(p.detected, isTrue);
      expect(p.dayOfMonth, 1);
      expect(p.expectedAmount, 50000);
      expect(p.nextAt, _at(2027, 1, 1, 0));
    });

    test('no salary means month end fallback', () {
      final Payday p = detectPayday(
        <Map<String, Object?>>[
          <String, Object?>{'amount': 500, 'occurred_at': _at(2026, 12, 10), 'body': 'cashback credited'},
        ],
        nowMs: _at(2026, 12, 28),
      );
      expect(p.detected, isFalse);
      expect(p.nextAt, _at(2027, 1, 1, 0));
      expect(p.expectedAmount, 0);
    });
  });

  test('safeToSpend reserves bills and subscriptions due before payday only',
      () {
    final int now = _at(2026, 12, 28);
    final Payday payday = Payday(
      nextAt: _at(2027, 1, 1, 0),
      dayOfMonth: 1,
      expectedAmount: 50000,
      detected: true,
    );
    final List<Map<String, Object?>> reminders = <Map<String, Object?>>[
      <String, Object?>{'kind': 'bill', 'status': 'pending', 'amount': 5000, 'due_at': _at(2026, 12, 30)},
      <String, Object?>{'kind': 'bill', 'status': 'pending', 'amount': 1000, 'due_at': _at(2027, 1, 5)},
      <String, Object?>{'kind': 'bill', 'status': 'done', 'amount': 999, 'due_at': _at(2026, 12, 29)},
      <String, Object?>{'kind': 'travel', 'status': 'pending', 'amount': 2000, 'due_at': _at(2026, 12, 30)},
    ];
    final List<Subscription> subs = <Subscription>[
      const Subscription(
        key: 'netflix', merchant: 'Netflix', amount: 500, cycle: BillingCycle.monthly,
        count: 2, lastAt: 0, nextAt: 0, category: '', messageId: null,
      ),
      const Subscription(
        key: 'gym', merchant: 'Gym', amount: 300, cycle: BillingCycle.monthly,
        count: 2, lastAt: 0, nextAt: 0, category: '', messageId: null,
      ),
    ];
    final List<Subscription> live = <Subscription>[
      Subscription(
        key: subs[0].key, merchant: subs[0].merchant, amount: 500,
        cycle: BillingCycle.monthly, count: 2, lastAt: _at(2026, 12, 2),
        nextAt: _at(2026, 12, 31), category: '', messageId: null,
      ),
      Subscription(
        key: subs[1].key, merchant: subs[1].merchant, amount: 300,
        cycle: BillingCycle.monthly, count: 2, lastAt: _at(2026, 12, 5),
        nextAt: _at(2027, 1, 3), category: '', messageId: null,
      ),
    ];
    final SafeToSpend s = safeToSpend(
      balance: 20000,
      reminders: reminders,
      subscriptions: live,
      payday: payday,
      nowMs: now,
    );
    expect(s.billsTotal, 5000);
    expect(s.billCount, 1);
    expect(s.subsTotal, 500);
    expect(s.subCount, 1);
    expect(s.reserved, 5500);
    expect(s.spendable, 14500);
    expect(s.daysLeft, 4);
    expect(s.perDay, closeTo(14500 / 4, 0.001));
    expect(s.tight, isFalse);

    // A bill long past the grace window is History on the Bills tab; it must not
    // inflate the reserved total (the "bills 3,60,332 · 0 items" bug).
    final SafeToSpend withOld = safeToSpend(
      balance: 20000,
      reminders: <Map<String, Object?>>[
        ...reminders,
        <String, Object?>{
          'kind': 'bill',
          'status': 'pending',
          'title': 'Old card statement',
          'amount': 360332.12,
          'due_at': now - 40 * kTrackerDayMs,
        },
      ],
      subscriptions: live,
      payday: payday,
      nowMs: now,
    );
    expect(withOld.billsTotal, 5000);
    expect(withOld.billCount, 1);
    expect(withOld.spendable, 14500);
  });

  group('history rules', () {
    final int now = _at(2026, 12, 28);

    test('a journey is history once its departure time has passed or it is settled', () {
      expect(tripIsHistory(<String, Object?>{'status': 'pending', 'due_at': now - 1}, nowMs: now), isTrue);
      expect(tripIsHistory(<String, Object?>{'status': 'pending', 'due_at': now + 60000}, nowMs: now), isFalse);
      expect(tripIsHistory(<String, Object?>{'status': 'done', 'due_at': now + 60000}, nowMs: now), isTrue);
      expect(tripIsHistory(<String, Object?>{'status': 'pending'}, nowMs: now), isFalse);
    });

    test('delivered parcels and stale updates are history; fresh ones are not', () {
      expect(parcelIsHistory({'status': 'delivered', 'last_update_at': now}, nowMs: now), isTrue);
      expect(parcelIsHistory({'status': 'out_for_delivery', 'last_update_at': now - 2 * kTrackerDayMs}, nowMs: now), isFalse);
      expect(parcelIsHistory({'status': 'out_for_delivery', 'last_update_at': now - 4 * kTrackerDayMs}, nowMs: now), isTrue);
      expect(parcelIsHistory({'status': 'in_transit', 'last_update_at': now - 10 * kTrackerDayMs}, nowMs: now), isFalse);
      expect(parcelIsHistory({'status': 'in_transit', 'last_update_at': now - 15 * kTrackerDayMs}, nowMs: now), isTrue);
      expect(parcelIsHistory({'status': 'in_transit'}, nowMs: now), isFalse,
          reason: 'an unknown age must not hide a parcelled message');
      expect(parcelAgeLabel({'last_update_at': now - 5 * kTrackerDayMs}, nowMs: now),
          '5 days without update');
    });
  });

  test('parcel stage labels say exactly where a parcel is', () {
    expect(parcelStageIndex('ordered'), 0);
    expect(parcelStageIndex('picked_up'), 1);
    expect(parcelStageIndex('in_transit'), 2);
    expect(parcelStageIndex('out_for_delivery'), 3);
    expect(parcelStageIndex('delivered'), 4);
    expect(parcelStageCaption('out_for_delivery'), 'Stage 4 of 5 · Out for delivery');
    expect(parcelStageCaption('in_transit'), 'Stage 3 of 5 · In transit');
    expect(kParcelStages, hasLength(5));
  });

  test('trip alarm helpers', () {
    expect(tripLeadLabel(60), '1 hour before');
    expect(tripLeadLabel(180), '3 hours before');
    expect(tripLeadLabel(1440), '1 day before');
    expect(kTripLeadChoices, containsAll(<int>[60, 180, 360, 1440]));
    expect(tripAlarmAt(100000000, 180), 100000000 - 180 * 60000);
  });
}
