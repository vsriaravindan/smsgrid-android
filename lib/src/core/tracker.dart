/// Tracker logic: subscriptions, payday forecast, safe-to-spend and trip alarms.
///
/// Everything here is pure Dart over rows the store already holds, with an
/// explicit clock, so every threshold can be tested without a phone or a
/// database. The screen only draws what these functions decide.
library;

import 'sort.dart' show kOverdueGraceMs;

const int kTrackerDayMs = 24 * 60 * 60 * 1000;

/// A repeating charge cadence. [minDays]/[maxDays] bound the gap between two
/// consecutive charges that still count as the same cycle — wide enough for
/// statement dates that drift over weekends, narrow enough that a second
/// one-off purchase at the same shop does not look like a subscription.
enum BillingCycle {
  weekly('Weekly', 7, 6, 8, 52 / 12),
  monthly('Monthly', 30, 25, 36, 1),
  quarterly('Quarterly', 91, 80, 100, 1 / 3),
  halfYearly('Half-yearly', 182, 170, 195, 1 / 6),
  yearly('Yearly', 365, 340, 385, 1 / 12);

  const BillingCycle(
    this.label,
    this.nominalDays,
    this.minDays,
    this.maxDays,
    this.monthsPerCharge,
  );

  final String label;
  final int nominalDays;
  final int minDays;
  final int maxDays;

  /// How many monthly charges one charge of this cycle equals.
  final double monthsPerCharge;

  double monthlyEquivalent(double amount) => amount * monthsPerCharge;
  double yearlyEquivalent(double amount) => amount * monthsPerCharge * 12;
}

class Subscription {
  const Subscription({
    required this.key,
    required this.merchant,
    required this.amount,
    required this.cycle,
    required this.count,
    required this.lastAt,
    required this.nextAt,
    required this.category,
    required this.messageId,
  });

  /// Normalised merchant key (lower-case, single-spaced).
  final String key;

  /// Display name from the latest charge.
  final String merchant;
  final double amount;
  final BillingCycle cycle;
  final int count;
  final int lastAt;
  final int nextAt;
  final String category;
  final int? messageId;

  double get monthlyEquivalent => cycle.monthlyEquivalent(amount);
  double get yearlyEquivalent => cycle.yearlyEquivalent(amount);

  /// True when the expected next charge date has already gone by.
  bool isLateAt(int nowMs) => nextAt < nowMs;

  /// JSON-safe map for the Tracker's last-view snapshot.
  Map<String, Object?> toJson() => <String, Object?>{
        'key': key,
        'merchant': merchant,
        'amount': amount,
        'cycle': cycle.name,
        'count': count,
        'lastAt': lastAt,
        'nextAt': nextAt,
        'category': category,
        'messageId': messageId,
      };

  /// Rebuild a cached subscription; null when the map is damaged or names a
  /// cycle this build does not know.
  static Subscription? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? cycleName = raw['cycle'];
    BillingCycle? cycle;
    for (final BillingCycle c in BillingCycle.values) {
      if (c.name == cycleName) {
        cycle = c;
        break;
      }
    }
    final Object? amount = raw['amount'];
    final Object? lastAt = raw['lastAt'];
    final Object? nextAt = raw['nextAt'];
    if (cycle == null || amount is! num || lastAt is! num || nextAt is! num) {
      return null;
    }
    return Subscription(
      key: '${raw['key'] ?? ''}',
      merchant: '${raw['merchant'] ?? ''}',
      amount: amount.toDouble(),
      cycle: cycle,
      count: (raw['count'] as num?)?.toInt() ?? 0,
      lastAt: lastAt.toInt(),
      nextAt: nextAt.toInt(),
      category: '${raw['category'] ?? 'other'}',
      messageId: (raw['messageId'] as num?)?.toInt(),
    );
  }
}

class _Charge {
  _Charge(this.at, this.amount, this.name, this.category, this.messageId);
  final int at;
  final double amount;
  final String name;
  final String category;
  final int? messageId;
}

String normaliseMerchant(Object? value) =>
    '${value ?? ''}'.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

/// Merchants that are not a brand: never propose these as subscriptions.
bool _usableMerchant(String key) {
  if (key.isEmpty) return false;
  const Set<String> generic = <String>{
    'unknown',
    'unknown merchant',
    'others',
    'other',
    'bank',
    'upi',
    'transfer',
    'merchant',
  };
  return !generic.contains(key) && key.length >= 2;
}

/// Find repeating charges among spend rows and return live subscriptions.
///
/// A subscription needs at least two charges at a consistent amount (within 2%
/// or ₹2) whose dates fit one [BillingCycle]. Irregular shoppers — three
/// different amounts at the same grocery — are ignored; a yearly insurance
/// premium is kept as [BillingCycle.yearly]. Anything whose expected next
/// charge is more than a fortnight past is treated as ended and dropped.
List<Subscription> detectSubscriptions(
  List<Map<String, Object?>> rows, {
  required int nowMs,
  Set<String> ignored = const <String>{},
}) {
  final Map<String, List<_Charge>> byMerchant = <String, List<_Charge>>{};
  for (final Map<String, Object?> row in rows) {
    final String key = normaliseMerchant(row['merchant']);
    if (!_usableMerchant(key) || ignored.contains(key)) continue;
    final double amount = (row['amount'] as num?)?.toDouble() ?? 0;
    final int? at = (row['occurred_at'] as num?)?.toInt();
    if (amount <= 0 || at == null || at <= 0) continue;
    final String name = '${row['merchant'] ?? ''}'.trim();
    final String category = '${row['category'] ?? ''}'.trim();
    final int? messageId = (row['message_id_ref'] as num?)?.toInt();
    byMerchant
        .putIfAbsent(key, () => <_Charge>[])
        .add(_Charge(at, amount, name, category, messageId));
  }

  final List<Subscription> out = <Subscription>[];
  for (final MapEntry<String, List<_Charge>> entry in byMerchant.entries) {
    final List<_Charge> charges = entry.value
      ..sort((_Charge a, _Charge b) => a.at.compareTo(b.at));
    for (final List<_Charge> cluster in _amountClusters(charges)) {
      if (cluster.length < 2) continue;
      final List<_Charge> dates = _collapseSameDay(cluster);
      if (dates.length < 2) continue;

      _CycleMatch? best;
      for (final BillingCycle cycle in BillingCycle.values) {
        final List<_Charge> chain = _bestChain(dates, cycle);
        if (chain.length < 2) continue;
        final double avgGap = _averageGap(chain);
        final double off = (avgGap / kTrackerDayMs - cycle.nominalDays).abs();
        if (best == null ||
            chain.length > best.chain.length ||
            (chain.length == best.chain.length && off < best.off)) {
          best = _CycleMatch(cycle, chain, avgGap, off);
        }
      }
      if (best == null) continue;

      final _Charge last = best.chain.last;
      final double gap = best.averageGap
          .clamp(best.cycle.minDays * kTrackerDayMs, best.cycle.maxDays * kTrackerDayMs)
          .toDouble();
      final int nextAt = (last.at + gap).round();
      // More than two weeks past the expected next charge: the subscription has
      // stopped, so it must not inflate "monthly commitments" or safe-to-spend.
      if (nextAt < nowMs - 14 * kTrackerDayMs) continue;

      final Map<String, int> categories = <String, int>{};
      for (final _Charge c in best.chain) {
        if (c.category.isNotEmpty) {
          categories[c.category] = (categories[c.category] ?? 0) + 1;
        }
      }
      String category = '';
      int top = 0;
      for (final MapEntry<String, int> e in categories.entries) {
        if (e.value > top) {
          top = e.value;
          category = e.key;
        }
      }
      out.add(Subscription(
        key: entry.key,
        merchant: last.name.isEmpty ? entry.key : last.name,
        amount: last.amount,
        cycle: best.cycle,
        count: best.chain.length,
        lastAt: last.at,
        nextAt: nextAt,
        category: category,
        messageId: last.messageId,
      ));
    }
  }
  out.sort((Subscription a, Subscription b) => a.nextAt.compareTo(b.nextAt));
  return out;
}

class _CycleMatch {
  const _CycleMatch(this.cycle, this.chain, this.averageGap, this.off);
  final BillingCycle cycle;
  final List<_Charge> chain;
  final double averageGap;
  final double off;
}

/// Split a merchant's charges into clusters whose amounts agree within ~2%.
List<List<_Charge>> _amountClusters(List<_Charge> charges) {
  final List<List<_Charge>> clusters = <List<_Charge>>[];
  final List<double> anchors = <double>[];
  for (final _Charge c in charges) {
    int found = -1;
    for (int i = 0; i < anchors.length; i++) {
      final double tolerance = anchors[i] * 0.02 > 2 ? anchors[i] * 0.02 : 2.0;
      if ((c.amount - anchors[i]).abs() <= tolerance) {
        found = i;
        break;
      }
    }
    if (found == -1) {
      clusters.add(<_Charge>[c]);
      anchors.add(c.amount);
    } else {
      clusters[found].add(c);
    }
  }
  return clusters;
}

/// One purchase can alert twice (bank + card). Collapse charges less than two
/// days apart inside a cluster so the duplicate does not create a fake cycle.
List<_Charge> _collapseSameDay(List<_Charge> sorted) {
  final List<_Charge> out = <_Charge>[];
  for (final _Charge c in sorted) {
    if (out.isNotEmpty && c.at - out.last.at < 2 * kTrackerDayMs) continue;
    out.add(c);
  }
  return out;
}

/// Longest run of charges whose consecutive gaps fit [cycle].
List<_Charge> _bestChain(List<_Charge> dates, BillingCycle cycle) {
  final int minGap = cycle.minDays * kTrackerDayMs;
  final int maxGap = cycle.maxDays * kTrackerDayMs;
  List<_Charge> best = <_Charge>[];
  List<_Charge> current = <_Charge>[];
  for (final _Charge c in dates) {
    if (current.isEmpty) {
      current = <_Charge>[c];
      continue;
    }
    final int gap = c.at - current.last.at;
    if (gap >= minGap && gap <= maxGap) {
      current.add(c);
    } else if (gap > maxGap) {
      if (current.length > best.length) best = List<_Charge>.from(current);
      current = <_Charge>[c];
    }
    // gap shorter than the cycle minimum: a stray purchase, skip it.
  }
  if (current.length > best.length) best = List<_Charge>.from(current);
  return best;
}

double _averageGap(List<_Charge> chain) {
  if (chain.length < 2) return 0;
  return (chain.last.at - chain.first.at) / (chain.length - 1);
}

/// Where the next salary lands, or the end of this month when no salary has
/// been seen yet.
class Payday {
  const Payday({
    required this.nextAt,
    required this.dayOfMonth,
    required this.expectedAmount,
    required this.detected,
  });

  final int nextAt;
  final int dayOfMonth;
  final double expectedAmount;
  final bool detected;

  String get label => detected ? 'day $dayOfMonth' : 'month end';
}

DateTime _clampedDate(int year, int month, int day) {
  final DateTime first = DateTime(year, month, 1);
  final int lastDay = DateTime(first.year, first.month + 1, 0).day;
  return DateTime(first.year, first.month, day > lastDay ? lastDay : day);
}

/// Detect a monthly salary from credit rows: the body must say salary (or
/// payroll), and the most common day of the month is treated as payday.
/// With no such credit, payday falls back to the 1st of next month.
Payday detectPayday(List<Map<String, Object?>> incomeRows, {required int nowMs}) {
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final List<({int at, double amount})> salaries = <({int at, double amount})>[];
  for (final Map<String, Object?> row in incomeRows) {
    final String text = '${row['body'] ?? row['raw'] ?? ''}'.toLowerCase();
    final double amount = (row['amount'] as num?)?.toDouble() ?? 0;
    final int? at = (row['occurred_at'] as num?)?.toInt();
    if (at == null || at <= 0 || amount < 500) continue;
    if (RegExp(r'\bsalar(?:y|ies)\b|\bpayroll\b|\bsal\s+cr\b').hasMatch(text)) {
      salaries.add((at: at, amount: amount));
    }
  }
  if (salaries.isEmpty) {
    return Payday(
      nextAt: DateTime(now.year, now.month + 1, 1).millisecondsSinceEpoch,
      dayOfMonth: 0,
      expectedAmount: 0,
      detected: false,
    );
  }
  salaries.sort((a, b) => a.at.compareTo(b.at));
  final List<({int at, double amount})> recent = salaries
      .where((s) => s.at > nowMs - 400 * kTrackerDayMs)
      .toList();
  final List<({int at, double amount})> source =
      recent.isEmpty ? salaries : recent;

  final Map<int, int> counts = <int, int>{};
  int latestDay = 1;
  for (final s in source) {
    final int day = DateTime.fromMillisecondsSinceEpoch(s.at).day;
    latestDay = day;
    counts[day] = (counts[day] ?? 0) + 1;
  }
  int day = latestDay;
  int bestCount = 0;
  for (final MapEntry<int, int> e in counts.entries) {
    if (e.value > bestCount || (e.value == bestCount && e.key == latestDay)) {
      bestCount = e.value;
      day = e.key;
    }
  }
  final List<double> amounts = source.map((s) => s.amount).toList()..sort();
  final double expected = amounts[amounts.length ~/ 2];

  DateTime candidate = _clampedDate(now.year, now.month, day);
  if (!candidate.isAfter(now)) {
    candidate = _clampedDate(now.year, now.month + 1, day);
  }
  return Payday(
    nextAt: candidate.millisecondsSinceEpoch,
    dayOfMonth: day,
    expectedAmount: expected,
    detected: true,
  );
}

/// The safe-to-spend answer for the current pay cycle.
class SafeToSpend {
  const SafeToSpend({
    required this.balance,
    required this.billsTotal,
    required this.subsTotal,
    required this.reserved,
    required this.spendable,
    required this.perDay,
    required this.daysLeft,
    required this.paydayAt,
    required this.paydayDetected,
    required this.expectedSalary,
    required this.billCount,
    required this.subCount,
  });

  final double balance;
  final double billsTotal;
  final double subsTotal;
  final double reserved;
  final double spendable;
  final double perDay;
  final int daysLeft;
  final int paydayAt;
  final bool paydayDetected;
  final double expectedSalary;
  final int billCount;
  final int subCount;

  /// True when the bills and subscriptions due before payday eat the balance.
  bool get tight => balance - reserved < 0;
}

/// Balance minus everything already promised before the next payday.
///
/// Bills are pending non-travel reminders with an amount, due before [payday]
/// (overdue bills are always before it). Subscriptions count when their next
/// expected charge falls before payday, unless a pending bill reminder already
/// names that merchant — that would reserve the same money twice.
SafeToSpend safeToSpend({
  required double balance,
  required List<Map<String, Object?>> reminders,
  required List<Subscription> subscriptions,
  required Payday payday,
  required int nowMs,
}) {
  final int limit = payday.nextAt;
  double bills = 0;
  int billCount = 0;
  final List<String> billTitles = <String>[];
  for (final Map<String, Object?> row in reminders) {
    if ((row['status'] as String?) != 'pending') continue;
    if ((row['kind'] as String?) == 'travel') continue;
    final double amount = (row['amount'] as num?)?.toDouble() ?? 0;
    final int? due = (row['due_at'] as num?)?.toInt();
    if (amount <= 0) continue;
    if (due != null && due >= limit) continue;
    // A bill more than the grace window past due is History on the Bills tab:
    // it is no longer drawn as active, so it must not silently reserve money in
    // Safe to Spend either. That mismatch was why the card could say
    // "₹3,60,332 bills · 0 items" — the total came from old reminders the list
    // no longer showed.
    if (due != null && due < nowMs - kOverdueGraceMs) continue;
    bills += amount;
    billCount++;
    billTitles.add(normaliseMerchant(row['title']));
  }
  double subs = 0;
  int subCount = 0;
  final int floor = nowMs - 14 * kTrackerDayMs;
  for (final Subscription sub in subscriptions) {
    if (sub.nextAt < floor || sub.nextAt >= limit) continue;
    final bool alreadyBilled = sub.key.isEmpty ||
        billTitles.any(
          (String title) =>
              title.isNotEmpty &&
              (title.contains(sub.key) || sub.key.contains(title)),
        );
    if (alreadyBilled) continue;
    subs += sub.amount;
    subCount++;
  }
  final double reserved = bills + subs;
  final double raw = balance - reserved;
  final double spendable = raw > 0 ? raw : 0;
  final int daysLeft =
      ((limit - nowMs) / kTrackerDayMs).ceil().clamp(1, 400);
  return SafeToSpend(
    balance: balance,
    billsTotal: bills,
    subsTotal: subs,
    reserved: reserved,
    spendable: spendable,
    perDay: spendable / daysLeft,
    daysLeft: daysLeft,
    paydayAt: limit,
    paydayDetected: payday.detected,
    expectedSalary: payday.expectedAmount,
    billCount: billCount,
    subCount: subCount,
  );
}

/// Departure-alarm lead choices offered on a trip card.
const List<int> kTripLeadChoices = <int>[60, 180, 360, 1440];

String tripLeadLabel(int minutes) {
  switch (minutes) {
    case 60:
      return '1 hour before';
    case 180:
      return '3 hours before';
    case 360:
      return '6 hours before';
    case 1440:
      return '1 day before';
    case 30:
      return '30 min before';
  }
  if (minutes % 60 == 0) {
    final int hours = minutes ~/ 60;
    return '$hours ${hours == 1 ? 'hour' : 'hours'} before';
  }
  return '$minutes min before';
}

/// The instant the departure alarm should ring.
int tripAlarmAt(int dueAt, int leadMinutes) =>
    dueAt - leadMinutes * 60 * 1000;

/// Whether a travel reminder belongs in History: it was settled, or its
/// departure time has already passed. A journey that left months ago is not an
/// upcoming trip, and leaving it on the Trips tab with an alarm picker was
/// noise the owner asked to remove.
bool tripIsHistory(Map<String, Object?> row, {required int nowMs}) {
  final String status = (row['status'] as String?) ?? 'pending';
  if (status != 'pending') return true;
  final int? due = (row['due_at'] as num?)?.toInt();
  return due != null && due < nowMs;
}

/// An "out for delivery" SMS goes stale quickly: the parcel normally arrives
/// that day or the next, so three days without a word means the tracking thread
/// is over. Other statuses get two weeks before they are treated as history.
const int kParcelOutForDeliveryStaleMs = 3 * kTrackerDayMs;
const int kParcelStaleMs = 14 * kTrackerDayMs;

/// Whether a parcel belongs in History: delivered, or no courier update for
/// long enough that it is no longer something to wait for today.
bool parcelIsHistory(Map<String, Object?> row, {required int nowMs}) {
  final String status = (row['status'] as String?) ?? '';
  if (status == 'delivered') return true;
  final int at = (row['last_update_at'] as num?)?.toInt() ?? 0;
  if (at <= 0) return false;
  final int limit = status == 'out_for_delivery'
      ? kParcelOutForDeliveryStaleMs
      : kParcelStaleMs;
  return nowMs - at > limit;
}

/// The five delivery stages, in order, as a person reads them.
const List<String> kParcelStages = <String>[
  'Ordered',
  'Picked up',
  'In transit',
  'Out for delivery',
  'Delivered',
];

/// Zero-based index of a courier status in [kParcelStages]. An unknown status
/// falls back to "In transit", the same default the card always used.
int parcelStageIndex(String status) {
  switch (status) {
    case 'ordered':
      return 0;
    case 'picked_up':
      return 1;
    case 'in_transit':
      return 2;
    case 'out_for_delivery':
      return 3;
    case 'delivered':
      return 4;
    default:
      return 2;
  }
}

/// "Stage 4 of 5 · Out for delivery" — which stage, in so many words.
String parcelStageCaption(String status) {
  final int i = parcelStageIndex(status);
  return 'Stage ${i + 1} of ${kParcelStages.length} · ${kParcelStages[i]}';
}

/// "12 days without update" for a stale parcel card, or empty when unknown.
String parcelAgeLabel(Map<String, Object?> row, {required int nowMs}) {
  final int at = (row['last_update_at'] as num?)?.toInt() ?? 0;
  if (at <= 0) return '';
  final int days = (nowMs - at) ~/ kTrackerDayMs;
  if (days <= 0) return 'updated today';
  return '$days ${days == 1 ? 'day' : 'days'} without update';
}
