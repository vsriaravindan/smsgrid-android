/// The one rule for "which day was this?" — local midnight, everywhere.
///
/// `Store.spendByDay` used to floor to UTC (`occurred_at / 86400000 * 86400000`)
/// while every screen it feeds keys on local midnight. On India time (UTC+5:30)
/// the two disagree for the first five and a half hours of every day, so a ₹500
/// spend at 02:00 IST was drawn in *yesterday's* bar while the list behind that
/// bar called it today, and today's own bar stayed empty until 05:30.
///
/// Pure Dart on purpose: this is the arithmetic the tests and the SQL both have
/// to agree on, and importing Flutter into it would make it untestable alone.
library;

/// Local midnight (milliseconds since epoch) of the local day [ms] falls in.
///
/// Built from local Y/M/D rather than `(ms ~/ 86400000) * 86400000` because the
/// epoch floor is UTC's midnight, not the phone's. Going through [DateTime]'s
/// constructor also keeps the answer right on a day with a DST shift.
int localDayStartMs(int ms) {
  final DateTime local = DateTime.fromMillisecondsSinceEpoch(ms);
  return DateTime(local.year, local.month, local.day).millisecondsSinceEpoch;
}
