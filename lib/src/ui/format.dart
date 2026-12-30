/// Formatting helpers shared by every screen.
///
/// Kept apart from the widgets so the render harness and the unit tests can use
/// them without pulling in a BuildContext.
library;

import 'package:intl/intl.dart';

import '../core/rail_stations.dart' show railStationName;

final NumberFormat _inr = NumberFormat.currency(
  locale: 'en_IN',
  symbol: '₹',
  decimalDigits: 0,
);

final NumberFormat _inrPaise = NumberFormat.currency(
  locale: 'en_IN',
  symbol: '₹',
  decimalDigits: 2,
);

final NumberFormat _counts = NumberFormat.decimalPattern('en_IN');

/// When true, clock labels use 24-hour time everywhere. Set by AppState from
/// the owner's preference; tests keep the 12-hour default.
bool use24HourFormat = false;

String _clock(DateTime at) => use24HourFormat
    ? DateFormat('HH:mm').format(at)
    : DateFormat.jm().format(at);

/// Whole-number count with Indian digit grouping: 4682 → "4,682".
///
/// Used wherever a running total sits on screen (stat tiles, filter pills) so
/// five-digit inboxes read at a glance instead of as a wall of digits.
String countLabel(int value) => _counts.format(value);

/// Rupees, exactly: whole rupees unless the value carries paise.
///
/// This is the only money formatter. There used to be a `moneyCompact` beside it
/// that printed `₹1L` / `₹19.4Cr` above a lakh, and the owner rejected it: the
/// figure on screen has to be the figure in the bank, not a rounded shorthand
/// they have to multiply back. `₹1,00,000` is what they read, in Indian grouping.
/// Narrow tiles stay readable because the widget shrinks the text to fit (see
/// [StatTile]) rather than because the number is abbreviated.
String money(num value, {bool forcePaise = false}) {
  if (value == value.roundToDouble() && !forcePaise) {
    return _inr.format(value).replaceAll('.00', '');
  }
  return _inrPaise.format(value);
}

/// What to show when the owner has asked for figures to be hidden.
const String kHiddenMoney = '••••';

/// `money`, but honouring the hide-everything switch.
///
/// Length is preserved-ish (a fixed mask) so layouts do not jump when toggled.
String moneyMaybe(num value, {required bool hidden, bool forcePaise = false}) =>
    hidden ? kHiddenMoney : money(value, forcePaise: forcePaise);

String signedMoney(num value) {
  final String prefix = value >= 0 ? '+' : '−';
  return '$prefix${money(value.abs())}';
}

/// "3 hours ago", "in 2 days", "Yesterday".
String relativeTime(int epochMs, {int? nowMs}) {
  final DateTime then = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now =
      DateTime.fromMillisecondsSinceEpoch(nowMs ?? DateTime.now().millisecondsSinceEpoch);
  final Duration diff = now.difference(then);
  final bool past = !diff.isNegative;
  final Duration magnitude = diff.abs();

  if (magnitude.inMinutes < 1) return 'just now';
  if (magnitude.inMinutes < 60) {
    final int m = magnitude.inMinutes;
    return past ? '${m}m ago' : 'in ${m}m';
  }
  if (magnitude.inHours < 24) {
    final int h = magnitude.inHours;
    return past ? '${h}h ago' : 'in ${h}h';
  }
  if (magnitude.inDays == 1) return past ? 'Yesterday' : 'Tomorrow';
  if (magnitude.inDays < 7) {
    final int d = magnitude.inDays;
    return past ? '${d}d ago' : 'in ${d}d';
  }
  return DateFormat('d MMM').format(then);
}

/// What a message list should show on the right: the clock for today, the day
/// otherwise. A row that says "Today" with no time is a row that hides the one
/// thing the user is scanning for.
String stampLabel(int epochMs, {int? nowMs}) {
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now =
      DateTime.fromMillisecondsSinceEpoch(nowMs ?? DateTime.now().millisecondsSinceEpoch);
  final bool sameDay = at.year == now.year && at.month == now.month && at.day == now.day;
  if (sameDay) return _clock(at);
  if (now.difference(at).inDays < 7) return DateFormat.E().format(at);
  return DateFormat('d MMM').format(at);
}

/// Absolute date for detail rows and expiry stamps.
String absoluteTime(int epochMs) {
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return use24HourFormat
      ? DateFormat('d MMM yyyy, HH:mm').format(at)
      : DateFormat('d MMM yyyy, h:mm a').format(at);
}

/// Clock only, for countdowns.
String clockTime(int epochMs) {
  final DateTime at = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return use24HourFormat ? DateFormat('HH:mm').format(at) : DateFormat.jm().format(at);
}

/// Section heading for a day bucket.
String dayLabel(int epochMs, {int? nowMs}) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now =
      DateTime.fromMillisecondsSinceEpoch(nowMs ?? DateTime.now().millisecondsSinceEpoch);
  final DateTime today = DateTime(now.year, now.month, now.day);
  final DateTime that = DateTime(d.year, d.month, d.day);
  final int delta = today.difference(that).inDays;
  if (delta == 0) return 'Today';
  if (delta == 1) return 'Yesterday';
  if (delta < 7) return DateFormat.EEEE().format(d);
  return DateFormat('d MMMM').format(d);
}

/// "in 3 days", "today", "2 days overdue" — the phrase a due date needs.
String dueLabel(int dueMs, {int? nowMs}) {
  final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final int deltaMs = dueMs - now;
  final int days = (deltaMs / 86400000).round();
  if (deltaMs < 0) {
    final int over = (-deltaMs / 86400000).ceil();
    if (over <= 1) return 'Overdue';
    return '$over days overdue';
  }
  if (days == 0) return 'Due today · ${clockTime(dueMs)}';
  if (days == 1) return 'Due tomorrow';
  if (days < 30) return 'In $days days';
  return DateFormat('d MMM').format(DateTime.fromMillisecondsSinceEpoch(dueMs));
}

/// Countdown for a one-time code: "8:42".
String countdown(int remainingMs) {
  if (remainingMs <= 0) return '0:00';
  final int total = (remainingMs / 1000).floor();
  final int minutes = total ~/ 60;
  final int seconds = total % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Title-cases a DLT header: "VM-HDFCBANK" → "Hdfcbank".
String titleCase(String value) {
  if (value.isEmpty) return value;
  final String lower = value.toLowerCase();
  return lower[0].toUpperCase() + lower.substring(1);
}

/// IST wall-clock labels for travel times.
///
/// Ticket times are printed in IST; formatting them through the device zone made
/// an emulator set to UTC show 07:30 for a 13:00 train. The app is Indian-SMS
/// first, so travel times read as the ticket prints them on every device.
const int kIstOffset = 330 * 60000;

String _two(int v) => v.toString().padLeft(2, '0');

String istTimeLabel(int epochMs) {
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch(epochMs + kIstOffset, isUtc: true);
  if (use24HourFormat) return '${_two(d.hour)}:${_two(d.minute)}';
  final int h12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
  return '$h12:${_two(d.minute)} ${d.hour < 12 ? 'AM' : 'PM'}';
}

String istDateTimeLabel(int epochMs) {
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch(epochMs + kIstOffset, isUtc: true);
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day} ${months[d.month - 1]} ${d.year}, ${istTimeLabel(epochMs)}';
}

String istDateLabel(int epochMs) {
  final DateTime d =
      DateTime.fromMillisecondsSinceEpoch(epochMs + kIstOffset, isUtc: true);
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day} ${months[d.month - 1]} ${d.year}';
}

/// "Coach B5 · Seat 11" (or "Seat 11" when only the seat is known).
String travelSeatLabel(Map<String, Object?> row) {
  final String coach = '${row['coach'] ?? ''}'.trim();
  final String seat = '${row['seat'] ?? ''}'.trim();
  if (seat.isEmpty && coach.isEmpty) return '';
  if (seat.isEmpty) return 'Coach $coach';
  if (coach.isEmpty) return 'Seat $seat';
  return 'Coach $coach · Seat $seat';
}

/// Every ticket detail parsed from a travel SMS, each explicitly labelled so a
/// coach code (S1, A3, B2) can never be read as a seat number:
/// Confirmed/RAC/WL · Class 3A · Coach B5 · Seat 11 · Lower · Board TJ ·
/// Train 22676 KARNATAKA EXP · TJ → TBM · Chart Prepared.
List<String> travelDetailBits(Map<String, Object?> row) {
  final List<String> bits = <String>[];
  final String status = '${row['ticket_status'] ?? ''}'.trim();
  if (status.isNotEmpty) bits.add(status);
  final String cls = '${row['travel_class'] ?? ''}'.trim();
  if (cls.isNotEmpty) bits.add('Class $cls');
  final String coach = '${row['coach'] ?? ''}'.trim();
  final String seat = '${row['seat'] ?? ''}'.trim();
  final String berth = '${row['berth'] ?? ''}'.trim();
  final List<String> placeBits = <String>[
    if (coach.isNotEmpty) 'Coach $coach',
    if (seat.isNotEmpty) 'Seat $seat',
    if (berth.isNotEmpty) berth,
  ];
  if (placeBits.isNotEmpty) bits.add(placeBits.join(' · '));
  final String boarding = '${row['boarding_point'] ?? ''}'.trim();
  if (boarding.isNotEmpty) bits.add('Board ${railStationName(boarding)}');
  final String trainNo = '${row['vehicle_no'] ?? ''}'.trim();
  final String trainName = '${row['train_name'] ?? ''}'.trim();
  if (trainNo.isNotEmpty || trainName.isNotEmpty) {
    bits.add(
      'Train ${<String>[trainNo, trainName].where((String s) => s.isNotEmpty).join(' ')}',
    );
  }
  final String from = '${row['from_code'] ?? ''}'.trim();
  final String to = '${row['to_code'] ?? ''}'.trim();
  if (from.isNotEmpty && to.isNotEmpty) {
    bits.add('${railStationName(from)} → ${railStationName(to)}');
  }
  final String chart = '${row['chart_status'] ?? ''}'.trim();
  if (chart.isNotEmpty) bits.add(chart);
  return bits;
}
