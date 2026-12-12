/// What the Due tab is allowed to call "overdue".
///
/// The page shows what is current by default, keeps genuinely-late items in
/// their own section, and demotes anything ignored for more than ten days. That
/// decision is one pure function, and these cases are its contract: if the ten-day
/// window moves, or "overdue" starts meaning something different here than it
/// does in the inbox, one of these tests fails instead of the screen quietly
/// shouting at the owner again.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

/// A fixed clock: 6 December 2026, 12:00 UTC.
final int kNow = DateTime.utc(2026, 12, 6, 12).millisecondsSinceEpoch;

const int kHour = 3600000;
const int kDay = 24 * kHour;

/// A reminder row, trimmed to the fields the grouping reads.
Map<String, Object?> row({String status = 'pending', int? dueAt}) {
  return <String, Object?>{'status': status, 'due_at': dueAt};
}

DueGroup groupFor({String status = 'pending', int? dueAt}) {
  return dueGroupOf(status: status, dueAt: dueAt, nowMs: kNow);
}

void main() {
  group('a pending reminder is grouped by its distance from now', () {
    test('three days overdue is overdue', () {
      expect(groupFor(dueAt: kNow - 3 * kDay), DueGroup.overdue);
    });

    test('eleven days overdue has been demoted to older', () {
      expect(
        groupFor(dueAt: kNow - 11 * kDay),
        DueGroup.older,
        reason: 'past the grace window a missed date stops shouting',
      );
    });

    test('exactly ten days overdue still counts as overdue', () {
      expect(
        groupFor(dueAt: kNow - 10 * kDay),
        DueGroup.overdue,
        reason: 'the grace window is inclusive, matching the rank tiers',
      );
    });

    test('due in two hours is today', () {
      expect(groupFor(dueAt: kNow + 2 * kHour), DueGroup.today);
    });

    test('due in three days is this week', () {
      expect(groupFor(dueAt: kNow + 3 * kDay), DueGroup.week);
    });

    test('due in twenty days is later', () {
      expect(groupFor(dueAt: kNow + 20 * kDay), DueGroup.later);
    });

    test('pending with no date falls into later rather than disappearing', () {
      expect(groupFor(), DueGroup.later);
    });
  });

  group('a reminder that is no longer pending is history', () {
    test('a paid bill is settled even when its date has passed', () {
      expect(groupFor(status: 'paid', dueAt: kNow - 30 * kDay), DueGroup.settled);
    });

    test('a done reminder is settled', () {
      expect(groupFor(status: 'done', dueAt: kNow - kDay), DueGroup.settled);
    });

    test('a row with no status is not drawn at all', () {
      expect(groupFor(status: '', dueAt: kNow), DueGroup.none);
    });
  });

  group('the caption describes only what the default view shows', () {
    test('names the overdue subset after the active count', () {
      final List<Map<String, Object?>> rows = <Map<String, Object?>>[
        row(dueAt: kNow + 2 * kHour),
        row(dueAt: kNow + 3 * kDay),
        row(dueAt: kNow - 3 * kDay),
      ];
      expect(dueCaption(rows, nowMs: kNow), '3 active · 1 overdue');
    });

    test('omits the overdue part when nothing is late', () {
      final List<Map<String, Object?>> rows = <Map<String, Object?>>[
        row(dueAt: kNow + 2 * kHour),
        row(dueAt: kNow + 20 * kDay),
      ];
      expect(dueCaption(rows, nowMs: kNow), '2 active');
    });

    test('leaves reminders past the grace window out of the count', () {
      final List<Map<String, Object?>> rows = <Map<String, Object?>>[
        row(dueAt: kNow + kHour),
        row(dueAt: kNow - 11 * kDay),
      ];
      expect(
        dueCaption(rows, nowMs: kNow),
        '1 active',
        reason: 'an ignored reminder is not work the owner still has',
      );
    });

    test('leaves settled reminders out of the count', () {
      final List<Map<String, Object?>> rows = <Map<String, Object?>>[
        row(dueAt: kNow + kHour),
        row(status: 'paid', dueAt: kNow + kDay),
      ];
      expect(dueCaption(rows, nowMs: kNow), '1 active');
    });

    test('stays truthful when nothing is current', () {
      expect(dueCaption(<Map<String, Object?>>[], nowMs: kNow), '0 active');
      expect(
        dueCaption(<Map<String, Object?>>[row(dueAt: kNow - 40 * kDay)], nowMs: kNow),
        '0 active',
      );
    });
  });

  group('the section order puts what is late first', () {
    test('overdue is the first section and only history hides behind the toggle', () {
      expect(DueGroup.values.first, DueGroup.overdue);
      expect(
        DueGroup.values.where((DueGroup g) => g.isHistory),
        <DueGroup>[DueGroup.older, DueGroup.settled],
        reason: 'current and overdue are the default view; the rest is history',
      );
      expect(DueGroup.older.isHistory, isTrue);
      expect(DueGroup.later.isHistory, isFalse);
    });
  });

  // The Due page shows what is still ahead of you, and puts what you already
  // missed behind its own strip. The rule is one predicate so the front and the
  // strip cannot disagree about where a row belongs — a reminder must appear in
  // exactly one of them, never both and never neither.
  group('a row belongs to exactly one strip', () {
    test('overdue rows are only on the overdue strip', () {
      expect(stripDraws(group: DueGroup.overdue, onlyOverdue: true), isTrue);
      expect(stripDraws(group: DueGroup.overdue, onlyOverdue: false), isFalse);
    });

    test('current rows are only on the front strip', () {
      for (final DueGroup g in <DueGroup>[
        DueGroup.today,
        DueGroup.week,
        DueGroup.later,
      ]) {
        expect(stripDraws(group: g, onlyOverdue: true), isFalse, reason: '$g');
        expect(stripDraws(group: g, onlyOverdue: false), isTrue, reason: '$g');
      }
    });

    test('every group lands somewhere, and only where it should', () {
      for (final DueGroup g in DueGroup.values) {
        final bool front = stripDraws(group: g, onlyOverdue: false);
        final bool late = stripDraws(group: g, onlyOverdue: true);
        expect(front && late, isFalse,
            reason: '$g cannot be in both strips');
      }
    });

    test('history stays behind the toggle on both strips', () {
      for (final DueGroup g in <DueGroup>[DueGroup.older, DueGroup.settled]) {
        expect(stripDraws(group: g, onlyOverdue: false, showSettled: false), isFalse);
        expect(stripDraws(group: g, onlyOverdue: true, showSettled: false), isFalse);
      }
    });
  });
}
