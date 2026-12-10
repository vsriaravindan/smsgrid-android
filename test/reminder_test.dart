/// What a reminder is, and — more importantly — what it is not.
///
/// The reference implementation emits a reminder for any message that contains a
/// date and the word "due", which produced reminders for personal chats, for
/// completed payments and for marketing nudges. That made the feature useless,
/// and these cases are the contract that replaces it.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/data/store.dart' show Store;

/// A fixed clock: 6 December 2026, 12:00 UTC.
final int kNow = DateTime.utc(2026, 12, 6, 12).millisecondsSinceEpoch;

Reminder? reminderFor(String body) => extractReminder(body, nowMs: kNow);

void main() {
  group('a reminder is not created for', () {
    test('a chat that mentions a booking reference', () {
      expect(reminderFor('Got the tickets. PNR is 4512879032. I will forward the PDF tonight.'), isNull);
      expect(reminderFor('Yes, booked. PNR 4512879032. Reaching by 8.'), isNull);
    });

    test('a payment that has already happened', () {
      expect(
        reminderFor('Your SBI account XX4409 has been debited by Rs 4,200.00 on 22Nov26 '
            'towards SIP AUTOPAY (MUTUAL FUND).'),
        isNull,
        reason: 'a completed debit is not a pending bill',
      );
    });

    test('a nudge that names no bill and no amount', () {
      expect(
        reminderFor('Your Paytm wallet KYC is due for renewal. Complete it by 31 Dec to keep '
            'using wallet services.'),
        isNull,
      );
    });

    test('a due date a month in the past', () {
      expect(
        reminderFor('Your credit card bill of Rs 900 was due on 1 Oct 2026.'),
        isNull,
        reason: 'a reminder that is born overdue is noise',
      );
    });

    test('a delivery message with no due date', () {
      expect(reminderFor('Your Ekart shipment FMPC2041883210 is out for delivery.'), isNull);
    });

    test('an empty message', () {
      expect(reminderFor(''), isNull);
    });
  });

  group('a reminder is created for', () {
    test('a credit card bill with a real due date and amount', () {
      final Reminder? r =
          reminderFor('Your HDFC Bank Credit Card XX3344 statement for Nov 2026 has been '
              'generated. Total due Rs 18,240.00 by 20 Dec 2026.');
      expect(r, isNotNull);
      expect(r!.kind, 'bill');
      expect(r.amount, 18240.0);
      expect(r.dueAt, isNotNull);
      expect(r.title.toLowerCase(), contains('hdfc'));
    });

    test('an electricity bill', () {
      final Reminder? r = reminderFor(
          'Your electricity bill of Rs 1,240 for Nov 2026 is due on 15 Dec 2026. Pay by 15 Dec to avoid disconnection.');
      expect(r?.kind, 'bill');
      expect(r?.amount, 1240.0);
    });

    test('a flight with a departure date', () {
      final Reminder? r = reminderFor(
          'Your flight 6E-2043 from BLR to DEL departs 14-12-2026 at 06:45. Web check-in open.');
      expect(r, isNotNull);
      expect(r!.kind, 'travel');
      expect(r.dueAt, isNotNull);
    });

    test('a train ticket with a PNR', () {
      final Reminder? r = reminderFor(
          'PNR 4512879032 Confirmed. Train 12627 KARNATAKA EXP, SBC to NDLS, '
          '20-Dec-2026 19:20, Coach S4.');
      expect(r?.kind, 'travel');
    });

    test('an IRCTC booking confirmation', () {
      // The wording IRCTC actually sends: the carrier word is "Train", the
      // journey date is spelled out, and the PNR is the whole point.
      final Reminder? r = reminderFor(
          'Dear Passenger, your Ticket has been Booked. PNR: 4512879032, '
          'Train: 12627 KARNATAKA EXP, Journey Date: 25-Dec-2026, Coach: S3, '
          'Seat: 42. Happy Journey!');
      expect(r?.kind, 'travel');
      expect(r?.dueAt, isNotNull);
      expect(r?.pnr, '4512879032');
    });

    test('a RedBus booking confirmation', () {
      final Reminder? r = reminderFor(
          'Your RedBus ticket is confirmed! PNR RB1234567, Journey date '
          '25 Dec 2026 at 22:30, Bengaluru to Chennai. Have a safe journey.');
      expect(r?.kind, 'travel');
      expect(r?.dueAt, isNotNull);
    });

    test('an AbhiBus booking from a brand with no word boundary', () {
      // "AbhiBus" has no standalone "bus" token, so a carrier list that only
      // knows the word "bus" misses the brand entirely.
      final Reminder? r = reminderFor(
          'AbhiBus: Booking confirmed. Your ticket for 25 Dec 2026 21:00 '
          'from Hyderabad to Vijayawada. PNR AB1234567.');
      expect(r?.kind, 'travel');
    });

    test('an appointment with a date', () {
      final Reminder? r = reminderFor(
          'Your appointment with Dr. Rao is confirmed for 12 Dec 2026 at 9:30 am.');
      expect(r?.kind, 'appointment');
    });
  });

  group('reminder fields', () {
    test('carry the amount, the issuer and a stable fingerprint', () {
      final Reminder? a = reminderFor(
          'HDFC Bank Credit Card bill of Rs 4,200 is due on 20 Dec 2026.');
      final Reminder? b = reminderFor(
          'HDFC Bank Credit Card statement: total due Rs 4,200 by 20 Dec 2026.');
      expect(a, isNotNull);
      expect(b, isNotNull);
      // Same issuer, same day → the store folds these into one reminder.
      expect(StoreFingerprint.of(a!), StoreFingerprint.of(b!));
    });
  });

  // A reminder that is due inside the hour used to be stored and never armed:
  // _notifyAt answered null whenever `dueAt` fell inside the next hour, so the
  // Due tab listed a bill whose alarm did not exist.
  group('when the alarm is armed', () {
    const int minute = 60 * 1000;

    test('a bill due in 30 minutes is armed, one minute from now', () {
      final int dueAt = kNow + 30 * minute;
      final int? notifyAt = Store.notifyAt(dueAt, kNow);
      expect(notifyAt, isNotNull,
          reason: 'a reminder due inside the hour must not be silently dropped');
      expect(notifyAt, kNow + minute,
          reason: 'fires once, shortly, rather than never');
      expect(notifyAt, lessThan(dueAt));
      expect(notifyAt!, greaterThan(kNow), reason: 'an alarm in the past fires at boot');
    });

    test('a bill due in 90 minutes is armed no later than its due time', () {
      final int dueAt = kNow + 90 * minute;
      final int? notifyAt = Store.notifyAt(dueAt, kNow);
      expect(notifyAt, isNotNull);
      expect(notifyAt, lessThanOrEqualTo(dueAt));
      expect(notifyAt, kNow + 60 * minute,
          reason: 'inside the day-before window, so it fires an hour from now');
    });

    test('a bill due in three days is armed the day before', () {
      final int dueAt = kNow + 3 * 24 * 60 * minute;
      expect(Store.notifyAt(dueAt, kNow), dueAt - 24 * 60 * minute);
    });

    test('a bill already past its due instant is not armed', () {
      expect(Store.notifyAt(kNow - minute, kNow), isNull);
      expect(Store.notifyAt(kNow, kNow), isNull,
          reason: 'due exactly now is already gone');
      expect(Store.notifyAt(null, kNow), isNull);
    });
  });
}

/// Mirrors the store's fingerprint rule closely enough to assert intent without
/// importing sqflite into a pure-logic test.
class StoreFingerprint {
  static String of(Reminder r) {
    final String head = r.title.split('—').first.trim().toLowerCase();
    final String issuer = head
        .replaceAll(RegExp(r'\bpayment\b'), '')
        .replaceAll(RegExp(r'\b(credit|debit|card|bank|statement|total|due)\b'), '')
        .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
        .trim();
    final DateTime d = DateTime.fromMillisecondsSinceEpoch(r.dueAt!, isUtc: true);
    return '${r.kind}|$issuer|${d.year}-${d.month}-${d.day}';
  }
}
