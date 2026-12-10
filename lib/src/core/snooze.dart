/// When a snoozed reminder should ring next.
///
/// Snooze is the one reminder action that has to be *pure*: it answers "when next"
/// from a choice and a clock, with no database and no platform. That matters
/// because the three choices are wall-clock rules, not durations — "tonight at
/// 18:00" is 18:00 local whatever time it is now, and "tomorrow morning" is 09:00
/// the next local day. A duration would drift with the hour the owner tapped it.
///
/// The choice moves the alarm (`notify_at`) and nothing else: `due_at` is when the
/// bill is actually due and `status` is whether it is still owed, and neither is
/// the owner's answer to "remind me again later".
library;

/// The three snooze choices the Due screen offers.
enum SnoozeChoice {
  /// An hour from now. A duration on purpose: "in an hour" means an hour.
  inOneHour,

  /// Tonight at 18:00 local, or 20:00 if it is already past that.
  thisEvening,

  /// Tomorrow at 09:00 local.
  tomorrowMorning,
}

/// The next instant a snoozed reminder should fire, in local time.
///
/// [nowMs] is epoch milliseconds; the returned value is too. Everything is built
/// from the local `DateTime`, so a phone set to Asia/Kolkata gets 09:00 IST and one
/// in London gets 09:00 GMT without either being a special case here.
///
/// Two edge rules, both from the owner's point of view rather than the code's:
///
///  * "This evening" whose 18:00 has already passed must not return a time in the
///    past — a snooze that fires immediately is a reminder the owner cannot get rid
///    of. It falls to 20:00 the same day, and if *that* has passed too, tomorrow
///    morning.
///  * "Tomorrow morning" is always strictly later than now, even when tapped at
///    09:00 exactly, because "remind me tomorrow" should mean tomorrow.
int snoozeUntil(SnoozeChoice choice, int nowMs) {
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  switch (choice) {
    case SnoozeChoice.inOneHour:
      return nowMs + Duration.millisecondsPerHour;

    case SnoozeChoice.thisEvening:
      // Late evening: 18:00 today is long gone, and a 20:00 that has also passed
      // would be a reminder in the past. Roll to tomorrow morning instead of
      // handing back a timestamp the scheduler cannot arm.
      final DateTime evening = DateTime(now.year, now.month, now.day, 18);
      if (evening.isAfter(now)) return evening.millisecondsSinceEpoch;
      final DateTime later = DateTime(now.year, now.month, now.day, 20);
      if (later.isAfter(now)) return later.millisecondsSinceEpoch;
      return snoozeUntil(SnoozeChoice.tomorrowMorning, nowMs);

    case SnoozeChoice.tomorrowMorning:
      // Three days forward and back to day one, not `now.add(Duration(days: 1))`:
      // adding a day is fine here, but constructing the date explicitly is what
      // keeps this correct across a daylight-saving change, where a fixed 24h
      // would land at 08:00 or 10:00 local.
      final DateTime tomorrow = DateTime(now.year, now.month, now.day + 1, 9);
      if (tomorrow.isAfter(now)) return tomorrow.millisecondsSinceEpoch;
      return DateTime(now.year, now.month, now.day + 2, 9).millisecondsSinceEpoch;
  }
}

/// The words on the button, which are also what the snackbar repeats back.
String snoozeLabel(SnoozeChoice choice) => switch (choice) {
      SnoozeChoice.inOneHour => 'In an hour',
      SnoozeChoice.thisEvening => 'This evening',
      SnoozeChoice.tomorrowMorning => 'Tomorrow morning',
    };

/// What to say after a snooze, naming the time so the owner does not have to trust
/// that it worked.
String snoozedMessage(String title, int untilMs) {
  final DateTime until = DateTime.fromMillisecondsSinceEpoch(untilMs);
  final String hh = until.hour.toString().padLeft(2, '0');
  final String mm = until.minute.toString().padLeft(2, '0');
  final DateTime now = DateTime.now();
  final bool today = until.year == now.year && until.month == now.month && until.day == now.day;
  final DateTime tomorrow = now.add(const Duration(days: 1));
  final bool isTomorrow =
      until.year == tomorrow.year && until.month == tomorrow.month && until.day == tomorrow.day;

  final String when = today ? 'today at $hh:$mm' : (isTomorrow ? 'tomorrow at $hh:$mm' : '$hh:$mm');
  return '$title will remind you again $when';
}
