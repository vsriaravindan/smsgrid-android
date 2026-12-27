/// JioPay daily-data alerts, parsed from the real SMS wording.
///
/// Jio sends two messages per threshold (English and Tamil) when the daily quota
/// crosses 50%, 90% and 100%. Every one states the percentage used and the
/// plan's daily quota in GB — "Daily Quota: 2.50 GB", "Daily Data Quota: 2.50
/// GB", "Daily quota as per plan :2.50 GB" and the Tamil equivalents — so the
/// elapsed share is read from the message instead of assumed.
///
/// A Jio plan can also sell total data packs ("Total Data Quota: 10.00 GB",
/// "available data"); those are not the daily quota and are deliberately
/// rejected. Daily alerts that share a calendar day collapse to the newest one
/// (English + Tamil twins arrive seconds apart with the same percentage), and
/// the quota is per day for the plan in force, so a different user's 1.5 GB or
/// 2 GB plan works with the same parser.
library;

/// One daily-data alert parsed from a Jio SMS.
class JioDailyAlert {
  const JioDailyAlert({
    required this.receivedAt,
    required this.percent,
    required this.quotaGb,
    this.phone,
    this.messageId,
  });

  /// When the phone received the SMS.
  final int receivedAt;

  /// Share of the daily quota used, 0–100, exactly as the SMS states it.
  final int percent;

  /// Daily quota in GB, read from the SMS ("Daily Quota: 2.50 GB").
  final double quotaGb;

  /// The Jio number printed in the SMS, when present.
  final String? phone;
  final int? messageId;

  double get usedGb => quotaGb * percent / 100;

  double get remainingGb {
    final double left = quotaGb - usedGb;
    return left < 0 ? 0 : left;
  }

  /// Progress-bar value, clamped to 0..1.
  double get fraction => percent.clamp(0, 100) / 100;

  String get quotaLabel => gbLabel(quotaGb);
}

/// The latest reading for one calendar day.
class JioDayUsage {
  const JioDayUsage({
    required this.dayStartMs,
    required this.latest,
    required this.alertCount,
  });

  /// Local midnight of the day, in epoch ms.
  final int dayStartMs;

  /// Newest alert that day (the highest threshold reached so far).
  final JioDailyAlert latest;

  /// How many alerts (English + Tamil) arrived that day.
  final int alertCount;

  double get fraction => latest.fraction;
}

/// What the Jio space draws: today's progress and the recent daily history.
class JioDataSummary {
  const JioDataSummary({
    required this.days,
    required this.today,
    required this.last,
    required this.quotaGb,
  });

  const JioDataSummary.empty()
      : days = const <JioDayUsage>[],
        today = null,
        last = null,
        quotaGb = null;

  /// Newest day first.
  final List<JioDayUsage> days;
  final JioDayUsage? today;

  /// Newest daily alert ever seen, even if it was not today.
  final JioDailyAlert? last;

  /// Daily quota for today when there is an alert, otherwise the most recent
  /// quota this Jio number reported.
  final double? quotaGb;

  bool get hasData => days.isNotEmpty;

  int get percent => today?.latest.percent ?? 0;

  double get usedGb => today?.latest.usedGb ?? 0;

  double get remainingGb =>
      today?.latest.remainingGb ?? (quotaGb ?? 0);

  double get fraction => today?.fraction ?? 0;

  String get quotaLabel => quotaGb == null ? '' : gbLabel(quotaGb!);
}

/// Format a GB figure without noisy trailing zeroes: 2.50 → "2.5 GB", 2.00 → "2 GB".
String gbLabel(double value) {
  String s = value.toStringAsFixed(2);
  if (s.contains('.')) {
    s = s.replaceFirst(RegExp(r'0+$'), '');
    s = s.replaceFirst(RegExp(r'\.$'), '');
  }
  return '$s GB';
}

final RegExp _percentRe = RegExp(r'(\d{1,3})\s*%');
final RegExp _phoneRe = RegExp(
  r'Jio\s*(?:Number|எண்)\s*[:：]?\s*(\d{10})',
  caseSensitive: false,
);

/// Total-data-pack / available-data alerts are not the daily quota.
final RegExp _notDailyRe = RegExp(
  r'\b(?:available\s+data|total\s+data\s+quota|remaining\s+data|plan\s+validity)\b',
  caseSensitive: false,
);
final RegExp _notDailyTaRe = RegExp(
  r'மொத்த\s+டேட்டா|மீதமுள்ள\s+டேட்டா|கிடைக்கும்\s+டேட்டாவில்',
);

/// Daily-quota labels in the four wordings Jio uses (English × 2, Tamil × 2).
final List<RegExp> _quotaPatterns = <RegExp>[
  RegExp(
    r'daily\s+(?:data\s+)?quota(?:\s+as\s+per\s+plan)?\s*[:：]?\s*'
    r'([0-9]+(?:\.[0-9]+)?)\s*GB',
    caseSensitive: false,
  ),
  RegExp(
    r'தினசரி\s+(?:டேட்டா\s+)?(?:ஒதுக்கீடு|கோட்டா)\s*[:：]?\s*'
    r'([0-9]+(?:\.[0-9]+)?)\s*GB',
  ),
  RegExp(
    r'திட்டத்தின்\s+படி\s+டேட்டா(?:\s+ஒதுக்கீடு)?\s*[:：]?\s*'
    r'([0-9]+(?:\.[0-9]+)?)\s*GB',
  ),
];

/// Parse one Jio SMS as a daily-data alert, or null when it is something else.
JioDailyAlert? parseJioDailyAlert(
  String body, {
  required int receivedAt,
  int? messageId,
}) {
  if (body.isEmpty) return null;
  final RegExpMatch? pct = _percentRe.firstMatch(body);
  if (pct == null) return null;
  if (_notDailyRe.hasMatch(body) || _notDailyTaRe.hasMatch(body)) return null;

  double? quota;
  for (final RegExp pattern in _quotaPatterns) {
    final RegExpMatch? m = pattern.firstMatch(body);
    if (m != null) {
      quota = double.tryParse(m.group(1)!);
      if (quota != null && quota > 0) break;
      quota = null;
    }
  }
  if (quota == null) return null;

  final int percent = int.tryParse(pct.group(1)!) ?? -1;
  if (percent < 0 || percent > 100) return null;

  return JioDailyAlert(
    receivedAt: receivedAt,
    percent: percent,
    quotaGb: quota,
    phone: _phoneRe.firstMatch(body)?.group(1),
    messageId: messageId,
  );
}

/// Local midnight for [epochMs].
int _localDayStart(int epochMs) {
  final DateTime local = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return DateTime(local.year, local.month, local.day).millisecondsSinceEpoch;
}

/// Group alerts into calendar days and pick out today's latest reading.
JioDataSummary summarizeJioData(
  Iterable<JioDailyAlert> alerts, {
  required int nowMs,
}) {
  final List<JioDailyAlert> sorted = alerts.toList()
    ..sort((JioDailyAlert a, JioDailyAlert b) {
      final int t = a.receivedAt.compareTo(b.receivedAt);
      if (t != 0) return t;
      return (a.messageId ?? 0).compareTo(b.messageId ?? 0);
    });
  if (sorted.isEmpty) return const JioDataSummary.empty();

  final Map<int, List<JioDailyAlert>> byDay = <int, List<JioDailyAlert>>{};
  for (final JioDailyAlert a in sorted) {
    byDay.putIfAbsent(_localDayStart(a.receivedAt), () => <JioDailyAlert>[]).add(a);
  }
  final List<JioDayUsage> days = <JioDayUsage>[
    for (final MapEntry<int, List<JioDailyAlert>> e in byDay.entries)
      JioDayUsage(
        dayStartMs: e.key,
        latest: e.value.last,
        alertCount: e.value.length,
      ),
  ]..sort((JioDayUsage a, JioDayUsage b) => b.dayStartMs.compareTo(a.dayStartMs));

  final int todayKey = _localDayStart(nowMs);
  JioDayUsage? today;
  for (final JioDayUsage d in days) {
    if (d.dayStartMs == todayKey) {
      today = d;
      break;
    }
  }
  final JioDailyAlert last = sorted.last;
  return JioDataSummary(
    days: days,
    today: today,
    last: last,
    quotaGb: today?.latest.quotaGb ?? last.quotaGb,
  );
}

/// Parse raw message rows from [Store.jioDataMessages] into the summary.
JioDataSummary jioSummaryFromRows(
  Iterable<Map<String, Object?>> rows, {
  required int nowMs,
}) {
  final List<JioDailyAlert> alerts = <JioDailyAlert>[];
  for (final Map<String, Object?> row in rows) {
    final JioDailyAlert? alert = parseJioDailyAlert(
      '${row['body'] ?? ''}',
      receivedAt: ((row['received_at'] as num?) ?? 0).toInt(),
      messageId: (row['id'] as num?)?.toInt(),
    );
    if (alert != null) alerts.add(alert);
  }
  return summarizeJioData(alerts, nowMs: nowMs);
}
