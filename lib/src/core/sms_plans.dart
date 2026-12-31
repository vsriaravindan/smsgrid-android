/// Offline prepaid plan catalog and carrier/plan detection for the PNR Status
/// confirmation.
///
/// The app bundles every Jio, Airtel and Vi prepaid plan it could fetch from
/// the operators' own plan listings (see `assets/plans.json`). When the owner
/// is about to send `PNR <number>` to 139, this engine reads their existing SMS
/// to work out:
///
/// 1. which operator they have (Jio, Airtel or Vi);
/// 2. which plan is active — from a recharge-success SMS first, then a plan
///    expiry reminder, then the daily data quota printed in usage alerts;
/// 3. whether that plan includes free SMS within India, and how many.
///
/// The rules are deliberately conservative. A free-SMS claim needs a current
/// base plan whose catalog entry includes SMS; an old recharge (past its
/// validity), a data add-on/top-up, an unknown plan or a plan with no outgoing
/// SMS all fall back to "Standard SMS charges apply." so the confirmation never
/// promises something the operator may charge for.
library;

import 'dart:convert';

import 'sender_key.dart' show senderBrand;

/// One prepaid plan from the bundled catalog.
class PlanCatalogEntry {
  const PlanCatalogEntry({
    required this.provider,
    required this.id,
    required this.label,
    required this.price,
    required this.validityDays,
    required this.validityText,
    required this.data,
    required this.dataPerDayGb,
    required this.voice,
    required this.smsFree,
    required this.smsPerDay,
    required this.smsTotal,
    required this.smsText,
    required this.category,
    required this.basePlan,
    required this.details,
    required this.source,
  });

  factory PlanCatalogEntry.fromJson(Map<String, dynamic> json) {
    double? toDouble(Object? v) => v is num ? v.toDouble() : double.tryParse('$v');
    int? toInt(Object? v) => v is num ? v.toInt() : int.tryParse('$v');
    return PlanCatalogEntry(
      provider: '${json['provider'] ?? ''}',
      id: '${json['id'] ?? ''}',
      label: '${json['label'] ?? ''}',
      price: toInt(json['price']) ?? 0,
      validityDays: toInt(json['validity_days']),
      validityText: json['validity_text'] as String?,
      data: json['data'] as String?,
      dataPerDayGb: toDouble(json['data_per_day_gb']),
      voice: json['voice'] as String?,
      smsFree: json['sms_free'] == true,
      smsPerDay: toInt(json['sms_per_day']),
      smsTotal: toInt(json['sms_total']),
      smsText: '${json['sms_text'] ?? ''}',
      category: '${json['category'] ?? ''}',
      basePlan: json['base_plan'] == true,
      details: '${json['details'] ?? ''}',
      source: '${json['source'] ?? ''}',
    );
  }

  final String provider;
  final String id;
  final String label;
  final int price;
  final int? validityDays;
  final String? validityText;
  final String? data;
  final double? dataPerDayGb;
  final String? voice;

  /// True only when the plan actually includes SMS in India.
  final bool smsFree;
  final int? smsPerDay;
  final int? smsTotal;
  final String smsText;
  final String category;

  /// True for a validity-carrying base plan that can be the owner's current
  /// plan. Data add-ons, top-ups and roaming packs are false: rechaging one
  /// does not replace the base plan or change its SMS allowance.
  final bool basePlan;
  final String details;
  final String source;

  bool get hasPerDaySms => smsFree && (smsPerDay ?? 0) > 0;
  bool get hasTotalSms => smsFree && (smsTotal ?? 0) > 0;
  bool get hasFreeSms => hasPerDaySms || hasTotalSms;
}

/// The bundled offline catalog, parsed once.
class PlanCatalog {
  const PlanCatalog(this.plans);

  factory PlanCatalog.fromJsonString(String raw) {
    final Object? decoded = jsonDecode(raw);
    if (decoded is! Map) return const PlanCatalog(<PlanCatalogEntry>[]);
    final Object? entries = decoded['plans'];
    if (entries is! List) return const PlanCatalog(<PlanCatalogEntry>[]);
    return PlanCatalog(<PlanCatalogEntry>[
      for (final Object? entry in entries)
        if (entry is Map)
          PlanCatalogEntry.fromJson(Map<String, dynamic>.from(entry)),
    ]);
  }

  final List<PlanCatalogEntry> plans;

  Iterable<PlanCatalogEntry> basePlansFor(String provider) => plans.where(
        (PlanCatalogEntry p) => p.basePlan && p.provider == provider,
      );

  List<PlanCatalogEntry> baseByPrice(String provider, int price) => <PlanCatalogEntry>[
        for (final PlanCatalogEntry p in basePlansFor(provider))
          if (p.price == price) p,
      ];

  List<PlanCatalogEntry> baseByDailyData(String provider, double gb) =>
      <PlanCatalogEntry>[
        for (final PlanCatalogEntry p in basePlansFor(provider))
          if (p.dataPerDayGb != null && (p.dataPerDayGb! - gb).abs() < 0.06) p,
      ];
}

/// How confidently the plan was identified.
enum SmsPlanEvidence {
  /// Nothing about the carrier or plan was found.
  none,

  /// The carrier is known but no current base plan could be matched.
  carrier,

  /// Inferred from daily data-quota alerts; all matching base plans share the
  /// same SMS allowance.
  quota,

  /// Suggested by the operator's own plan-expiry reminder (price + validity +
  /// daily data).
  planReminder,

  /// Matched a successful recharge message to a base plan.
  recharge,
}

/// What the confirmation dialog should say about the 139 SMS.
class SmsPlanAdvice {
  const SmsPlanAdvice({
    this.provider,
    this.planLabel,
    this.freeSms = false,
    this.smsPerDay,
    this.smsTotal,
    this.evidence = SmsPlanEvidence.none,
    this.carriersSeen = const <String>[],
    this.planConfirmed = false,
  });

  const SmsPlanAdvice.unknown()
      : provider = null,
        planLabel = null,
        freeSms = false,
        smsPerDay = null,
        smsTotal = null,
        evidence = SmsPlanEvidence.none,
        carriersSeen = const <String>[],
        planConfirmed = false;

  /// The operator selected for the advice (the one with the newest plan
  /// evidence), or null when no operator could be identified.
  final String? provider;

  /// The plan to name in the dialog, e.g. "Jio ₹3599 · 365 days · 2.5 GB/day"
  /// or, when only the daily data is known, "Jio 2.5 GB/day plan".
  final String? planLabel;

  /// True only when the plan is known to include free SMS within India.
  final bool freeSms;
  final int? smsPerDay;
  final int? smsTotal;
  final SmsPlanEvidence evidence;

  /// Every operator seen in the phone's carrier messages (for dual-SIM caution).
  final List<String> carriersSeen;

  /// True when a concrete catalog plan was matched (recharge/reminder), false
  /// when only the daily data quota was inferred.
  final bool planConfirmed;

  bool get hasFreeSms => freeSms && ((smsPerDay ?? 0) > 0 || (smsTotal ?? 0) > 0);

  String get headline =>
      hasFreeSms ? 'Free SMS within India' : 'Standard SMS charges apply.';

  String? get summary {
    if (hasFreeSms) {
      return 'You have $provider and your current plan supports free SMS within India.';
    }
    if (provider == null) {
      return 'Sending one SMS to 139 may be charged on your mobile account.';
    }
    if (planLabel != null) {
      return 'Your current plan does not include free SMS.';
    }
    return 'You have $provider, but your current plan could not be identified from SMS.';
  }

  String? get allowanceSentence {
    if (!hasFreeSms) return null;
    if ((smsPerDay ?? 0) > 0) {
      return 'Includes $smsPerDay free SMS per day within India.';
    }
    if ((smsTotal ?? 0) > 0) {
      return 'Includes $smsTotal free SMS within India.';
    }
    return null;
  }

  /// Where the plan information came from, plus a dual-SIM caution when more
  /// than one operator appears in the phone's messages.
  String get sourceNote {
    final String base;
    switch (evidence) {
      case SmsPlanEvidence.recharge:
        base = 'Based on your $provider recharge messages on this phone.';
      case SmsPlanEvidence.planReminder:
        base = 'Based on your $provider plan messages on this phone.';
      case SmsPlanEvidence.quota:
        base = 'Based on your $provider daily data alerts on this phone.';
      case SmsPlanEvidence.carrier:
        base = 'Based on $provider messages on this phone.';
      case SmsPlanEvidence.none:
        base = '';
    }
    final bool dualSim = carriersSeen.length > 1;
    if (base.isEmpty) {
      return dualSim
          ? 'Multiple operators found in SMS — sending uses your default SMS SIM.'
          : '';
    }
    if (!dualSim) return base;
    return '$base Multiple operators found in SMS — sending uses your default SMS SIM.';
  }

  /// Signature persisted with "Remember my choice": the dialog is skipped only
  /// while the operator/plan/free-SMS state is unchanged. If the plan changes
  /// (for example free SMS becomes paid), the owner sees the new advice once.
  String get rememberKey {
    return '${hasFreeSms ? 'free' : 'paid'}:${provider ?? 'unknown'}:'
        '${planLabel ?? ''}:${smsPerDay ?? 0}:${smsTotal ?? 0}';
  }
}

final RegExp _jioBrandRe = RegExp(
  r'^(?:JIO|JIOPAY|JIOINF|JIONET|JIOSVC|JIORECH|JIOPRE|JIOPOST|JIOTEL|JIOMOB)$',
);
final RegExp _airtelBrandRe = RegExp(r'^(?:AIRTEL|AIRTL)$');
final RegExp _viBrandRe = RegExp(
  r'^(?:VI|VILOTP|VODAFONE|VODA|IDEA|VIAPP|MYVI|VIIND|VIMOB|VICARE|VISERV|VITEL)$',
);

/// The operator when the SMS came from that operator's own service sender.
String? carrierFromSender(String sender) {
  final String brand = senderBrand(sender).toUpperCase();
  if (brand.isEmpty) return null;
  if (_jioBrandRe.hasMatch(brand)) return 'Jio';
  if (_airtelBrandRe.hasMatch(brand)) return 'Airtel';
  if (_viBrandRe.hasMatch(brand)) return 'Vi';
  return null;
}

final RegExp _jioNumberRe = RegExp(
  r'jio\s*(?:number|no\.?|எண்)',
  caseSensitive: false,
);
final RegExp _jioPhoneRe = RegExp(
  r'\bjio\b\s*[:#]?\s*[6-9]\d{9}\b',
  caseSensitive: false,
);
final RegExp _myJioRe = RegExp(r'\bmyjio\b', caseSensitive: false);
final RegExp _teamJioRe = RegExp(r'\bteam\s+jio\b', caseSensitive: false);
final RegExp _jioServiceRe = RegExp(
  r'\bjio\s+(?:recharge|prepaid|sim|customer|plan)\b',
  caseSensitive: false,
);

/// Operator named by an SMS body when the sender is a generic/promotional
/// route (for example Jio's plan-expiry reminders from a numeric sender).
/// Deliberately avoids matching JioHotstar/JioMart/JioPC etc. as the carrier.
String? carrierFromBody(String body) {
  if (body.isEmpty) return null;
  if (_jioNumberRe.hasMatch(body) ||
      _jioPhoneRe.hasMatch(body) ||
      _myJioRe.hasMatch(body) ||
      _teamJioRe.hasMatch(body) ||
      _jioServiceRe.hasMatch(body)) {
    return 'Jio';
  }
  if (!RegExp(r'airtel\s+payments\s+bank', caseSensitive: false).hasMatch(body) &&
      (RegExp(r'\bairtel\s+(?:number|prepaid|plan|recharge|sim|customer)\b',
              caseSensitive: false)
          .hasMatch(body) ||
      RegExp(r'\brecharg\w*\s+with\s+airtel\b', caseSensitive: false)
          .hasMatch(body))) {
    return 'Airtel';
  }
  if (RegExp(r'\bvi\s+(?:number|prepaid|plan|recharge|sim|customer)\b',
          caseSensitive: false)
      .hasMatch(body) ||
      RegExp(r'\bmyvi\b', caseSensitive: false).hasMatch(body) ||
      RegExp(r'\bvodafone\s+idea\b', caseSensitive: false).hasMatch(body) ||
      RegExp(r'\brecharg\w*\s+with\s+vi\b', caseSensitive: false).hasMatch(body)) {
    return 'Vi';
  }
  return null;
}

String? carrierOfMessage(String sender, String body) =>
    carrierFromSender(sender) ?? carrierFromBody(body);

final RegExp _successRe = RegExp(
  r'\b(?:success|successful|successfully|activated|completed|done)\b'
  r'|\b(?:is|now|been|already)\s+active\b|ஆக்டிவேட்|வெற்றி',
  caseSensitive: false,
);
final RegExp _rechargeWordRe = RegExp(
  r'\b(?:recharg\w*|plan|pack)\b|ரீசார்ஜ்|பிளான்',
  caseSensitive: false,
);
final RegExp _rechargeAmountRe1 = RegExp(
  r'(?:(?:rs\.?|₹|inr)\s*)([0-9][0-9,]*(?:\.[0-9]+)?)\s*(?:/-|-)?\s*(?:recharge|plan|pack)\b',
  caseSensitive: false,
);
final RegExp _currencyAmountRe = RegExp(
  r'(?:₹|\brs\.?|\binr)\s*([0-9][0-9,]*(?:\.[0-9]+)?)',
  caseSensitive: false,
);
final RegExp _offerAmountRe = RegExp(
  r'cashback|offer|coupon|voucher|discount|bonus|reward|unlock|save\b',
  caseSensitive: false,
);
final RegExp _addOnWordRe = RegExp(
  r'\b(?:data\s+pack|add[- ]?on|top[- ]?up|topup|talktime|talk\s+time|roaming\s+pack|isd\s+pack|sms\s+pack)\b',
  caseSensitive: false,
);
final RegExp _rechargeAmountRe2 = RegExp(
  r'\b(?:recharge|plan|pack)\s+(?:of|for|worth|at)?\s*(?:rs\.?|₹|inr)\s*([0-9][0-9,]*(?:\.[0-9]+)?)',
  caseSensitive: false,
);
final RegExp _rechargeAmountRe3 = RegExp(
  r'\b(?:recharged|recharge)\s+(?:with|by|for)\s+(?:rs\.?|₹|inr)\s*([0-9][0-9,]*(?:\.[0-9]+)?)',
  caseSensitive: false,
);

int? _parseAmount(String digits) {
  final String clean = digits.replaceAll(',', '').split('.').first;
  final int? value = int.tryParse(clean);
  if (value == null || value <= 0) return null;
  return value;
}

/// Price of a successful recharge/plan-activation SMS, or null for anything
/// that is not a confirmation (offers, reminders, failed recharges).
int? rechargeAmount(String body) {
  if (body.isEmpty) return null;
  if (!_rechargeWordRe.hasMatch(body) || !_successRe.hasMatch(body)) return null;
  // "Recharge of Rs 349 failed" carries no success word and is rejected above.
  // "Recharge with Rs 349 and get ..." also lacks a success word. Anything that
  // reaches here is a success/activation sentence; pick the amount closest to
  // the recharge/plan word.
  for (final RegExp pattern in <RegExp>[
    _rechargeAmountRe1,
    _rechargeAmountRe2,
    _rechargeAmountRe3,
  ]) {
    final RegExpMatch? match = pattern.firstMatch(body);
    if (match != null) {
      final int? value = _parseAmount(match.group(1)!);
      if (value != null) return value;
    }
  }
  // Wording not covered above ("Recharge successful! Rs. 349 credited..."):
  // accept the nearest currency amount that sits in a recharge/plan clause and
  // is not a cashback/offer figure.
  for (final RegExpMatch match in _currencyAmountRe.allMatches(body)) {
    final int? value = _parseAmount(match.group(1)!);
    if (value == null) continue;
    final int from = match.start > 35 ? match.start - 35 : 0;
    final int to = match.end + 35 < body.length ? match.end + 35 : body.length;
    final String window = body.substring(from, to);
    if (_offerAmountRe.hasMatch(window)) continue;
    if (!_rechargeWordRe.hasMatch(window)) continue;
    return value;
  }
  return null;
}

class _PlanReminderHint {
  const _PlanReminderHint(this.price, this.validityDays, this.dataPerDayGb);
  final int price;
  final int? validityDays;
  final double? dataPerDayGb;
}

_PlanReminderHint? _planReminderHint(String body) {
  if (body.isEmpty) return null;
  final String lower = body.toLowerCase();
  final bool expiry =
      RegExp(r'(?:plan|pack|பிளான்)[^.]{0,60}(?:expir|ending|விரைவில்|முடிவடைய)')
          .hasMatch(lower);
  final bool wantsRecharge = RegExp(r'recharge|ரீசார்ஜ்').hasMatch(lower);
  if (!expiry || !wantsRecharge) return null;
  final RegExpMatch? priceMatch =
      RegExp(r'(?:₹|rs\.?|inr)\s*([0-9][0-9,]*(?:\.[0-9]+)?)', caseSensitive: false)
          .firstMatch(body);
  if (priceMatch == null) return null;
  final int? price = _parseAmount(priceMatch.group(1)!);
  if (price == null) return null;
  int? days;
  final RegExpMatch? daysMatch =
      RegExp(r'(\d+)\s*(?:days?|நாட்களுக்கு|நாட்கள்)', caseSensitive: false)
          .firstMatch(body);
  if (daysMatch != null) days = int.tryParse(daysMatch.group(1)!);
  double? dailyGb;
  final RegExpMatch? gbMatch =
      RegExp(r'([0-9]+(?:\.[0-9]+)?)\s*GB\s*/\s*(?:day|நாள்)', caseSensitive: false)
          .firstMatch(body);
  if (gbMatch != null) dailyGb = double.tryParse(gbMatch.group(1)!);
  return _PlanReminderHint(price, days, dailyGb);
}

final List<RegExp> _dailyQuotaPatterns = <RegExp>[
  RegExp(
    r'daily\s+(?:data\s+)?quota(?:\s+as\s+per\s+plan)?\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)\s*GB',
    caseSensitive: false,
  ),
  RegExp(
    r'daily\s+data\s+(?:quota|limit|pack)\s*(?:of|is|:)?\s*([0-9]+(?:\.[0-9]+)?)\s*GB',
    caseSensitive: false,
  ),
  RegExp(
    r'([0-9]+(?:\.[0-9]+)?)\s*GB\s*(?:/\s*day|per\s*day|daily)\b',
    caseSensitive: false,
  ),
  RegExp(
    r'தினசரி\s+(?:டேட்டா\s+)?(?:ஒதுக்கீடு|கோட்டா)\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)\s*GB',
  ),
  RegExp(
    r'திட்டத்தின்\s+படி\s+டேட்டா(?:\s+ஒதுக்கீடு)?\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)\s*GB',
  ),
];

/// Daily data quota in GB printed in a usage/quota alert, or null.
double? dailyQuotaGb(String body) {
  if (body.isEmpty) return null;
  for (int i = 0; i < _dailyQuotaPatterns.length; i++) {
    final RegExpMatch? match = _dailyQuotaPatterns[i].firstMatch(body);
    if (match == null) continue;
    // The bare "GB/day" pattern is only trusted in a data-usage/plan context,
    // not in a marketing message that merely advertises another pack.
    if (i == 2) {
      final String lower = body.toLowerCase();
      final bool context = lower.contains('quota') ||
          lower.contains('usage') ||
          lower.contains('used') ||
          lower.contains('exhaust') ||
          lower.contains('daily data') ||
          lower.contains('plan');
      if (!context) continue;
    }
    final double? value = double.tryParse(match.group(1)!);
    if (value != null && value > 0) return value;
  }
  return null;
}

String _gbLabel(double value) {
  String s = value.toStringAsFixed(2);
  if (s.contains('.')) {
    s = s.replaceFirst(RegExp(r'0+$'), '');
    s = s.replaceFirst(RegExp(r'\.$'), '');
  }
  return '$s GB';
}

class _PlanMessage {
  _PlanMessage({
    required this.id,
    required this.sender,
    required this.body,
    required this.receivedAt,
    required this.carrier,
  });

  final int id;
  final String sender;
  final String body;
  final int receivedAt;
  final String? carrier;
}

class _QuotaReading {
  const _QuotaReading(this.gb, this.receivedAt);
  final double gb;
  final int receivedAt;
}

PlanCatalogEntry? _pickCandidate(
  List<PlanCatalogEntry> candidates, {
  double? quotaGb,
  int? validityDays,
  double? hintDataGb,
}) {
  if (candidates.isEmpty) return null;
  List<PlanCatalogEntry> list = candidates;
  if (validityDays != null) {
    final List<PlanCatalogEntry> byValidity = <PlanCatalogEntry>[
      for (final PlanCatalogEntry p in list)
        if (p.validityDays == validityDays) p,
    ];
    if (byValidity.isNotEmpty) list = byValidity;
  }
  if (hintDataGb != null) {
    final List<PlanCatalogEntry> byHint = <PlanCatalogEntry>[
      for (final PlanCatalogEntry p in list)
        if (p.dataPerDayGb != null && (p.dataPerDayGb! - hintDataGb).abs() < 0.06) p,
    ];
    if (byHint.isNotEmpty) list = byHint;
  }
  if (quotaGb != null) {
    final List<PlanCatalogEntry> byQuota = <PlanCatalogEntry>[
      for (final PlanCatalogEntry p in list)
        if (p.dataPerDayGb != null && (p.dataPerDayGb! - quotaGb).abs() < 0.06) p,
    ];
    if (byQuota.isNotEmpty) list = byQuota;
  }
  // Prefer a plan that includes SMS, then the one with the longest validity
  // (the user's current plan if several variants share a price).
  list = List<PlanCatalogEntry>.from(list)
    ..sort((PlanCatalogEntry a, PlanCatalogEntry b) {
      if (a.hasFreeSms != b.hasFreeSms) return a.hasFreeSms ? -1 : 1;
      final int v = (b.validityDays ?? 0).compareTo(a.validityDays ?? 0);
      if (v != 0) return v;
      return a.id.compareTo(b.id);
    });
  return list.first;
}

SmsPlanAdvice _adviceFromPlan(
  PlanCatalogEntry plan, {
  required SmsPlanEvidence evidence,
  required List<String> carriersSeen,
  required bool confirmed,
}) {
  return SmsPlanAdvice(
    provider: plan.provider,
    planLabel: plan.label,
    freeSms: plan.hasFreeSms,
    smsPerDay: plan.smsPerDay,
    smsTotal: plan.smsTotal,
    evidence: evidence,
    carriersSeen: List<String>.unmodifiable(carriersSeen),
    planConfirmed: confirmed,
  );
}

/// Read the owner's SMS rows and decide what the PNR status confirmation should
/// say about the cost of sending to 139.
SmsPlanAdvice advisePnrSms({
  required Iterable<Map<String, Object?>> rows,
  required PlanCatalog catalog,
  required int nowMs,
}) {
  const int dayMs = 86400000;
  const int carrierWindow = 180 * dayMs;
  const int quotaWindow = 45 * dayMs;
  const int expiryGrace = dayMs;

  final List<_PlanMessage> messages = <_PlanMessage>[];
  for (final Map<String, Object?> row in rows) {
    final String sender = '${row['sender'] ?? ''}';
    final String body = '${row['body'] ?? ''}';
    if (body.isEmpty) continue;
    final int receivedAt = ((row['received_at'] as num?) ?? 0).toInt();
    final int id = ((row['id'] as num?) ?? 0).toInt();
    messages.add(_PlanMessage(
      id: id,
      sender: sender,
      body: body,
      receivedAt: receivedAt,
      carrier: carrierOfMessage(sender, body),
    ));
  }
  messages.sort((_PlanMessage a, _PlanMessage b) {
    final int t = b.receivedAt.compareTo(a.receivedAt);
    if (t != 0) return t;
    return b.id.compareTo(a.id);
  });

  // Only carriers with a real plan/usage/recharge signal count toward the
  // dual-SIM caution; a stray OTP or welcome SMS from a past SIM does not.
  final Set<String> seen = <String>{};
  for (final _PlanMessage m in messages) {
    final String? c = m.carrier;
    if (c == null) continue;
    if (nowMs - m.receivedAt > carrierWindow) continue;
    if (rechargeAmount(m.body) != null ||
        _planReminderHint(m.body) != null ||
        dailyQuotaGb(m.body) != null) {
      seen.add(c);
    }
  }
  final List<String> carriersSeen = seen.toList()..sort();

  // Latest recent daily quota per operator (used to choose between same-price
  // variants and as the fallback evidence when no recharge message is present).
  final Map<String, _QuotaReading> latestQuota = <String, _QuotaReading>{};
  for (final _PlanMessage m in messages) {
    final String? c = m.carrier;
    if (c == null) continue;
    if (nowMs - m.receivedAt > quotaWindow) continue;
    final double? gb = dailyQuotaGb(m.body);
    if (gb == null) continue;
    latestQuota.putIfAbsent(c, () => _QuotaReading(gb, m.receivedAt));
  }

  bool isFresh(_PlanMessage m, PlanCatalogEntry plan) {
    final int? days = plan.validityDays;
    if (days == null || days <= 0) return true;
    final int expiry = m.receivedAt + days * dayMs + expiryGrace;
    return nowMs <= expiry;
  }

  // 1. Successful recharge / plan-activation messages, newest first. Add-on
  // data packs and top-ups are skipped: they do not replace the base plan, so
  // an older base recharge is still the active plan. For a given operator the
  // newest base-plan recharge is the last plan purchased; if that plan has
  // expired, older recharges for the same operator are not resurrected.
  final Set<String> staleRechargeCarriers = <String>{};
  for (final _PlanMessage m in messages) {
    final String? carrier = m.carrier;
    if (carrier == null) continue;
    if (staleRechargeCarriers.contains(carrier)) continue;
    if (_addOnWordRe.hasMatch(m.body)) continue;
    final int? price = rechargeAmount(m.body);
    if (price == null) continue;
    final List<PlanCatalogEntry> candidates = catalog.baseByPrice(carrier, price);
    if (candidates.isEmpty) continue;
    final _QuotaReading? quota = latestQuota[carrier];
    final PlanCatalogEntry? plan = _pickCandidate(candidates, quotaGb: quota?.gb);
    if (plan == null) continue;
    if (!isFresh(m, plan)) {
      staleRechargeCarriers.add(carrier);
      continue;
    }
    return _adviceFromPlan(
      plan,
      evidence: SmsPlanEvidence.recharge,
      carriersSeen: carriersSeen,
      confirmed: true,
    );
  }

  // 2. The operator's own plan-expiry reminder (price + validity + daily data).
  // Used only when no recharge confirmation was found.
  for (final _PlanMessage m in messages) {
    final String? carrier = m.carrier;
    if (carrier == null) continue;
    if (staleRechargeCarriers.contains(carrier)) continue;
    final _PlanReminderHint? hint = _planReminderHint(m.body);
    if (hint == null) continue;
    final List<PlanCatalogEntry> candidates = catalog.baseByPrice(carrier, hint.price);
    if (candidates.isEmpty) continue;
    final PlanCatalogEntry? plan = _pickCandidate(
      candidates,
      quotaGb: latestQuota[carrier]?.gb,
      validityDays: hint.validityDays,
      hintDataGb: hint.dataPerDayGb,
    );
    if (plan == null) continue;
    if (!isFresh(m, plan)) continue;
    return _adviceFromPlan(
      plan,
      evidence: SmsPlanEvidence.planReminder,
      carriersSeen: carriersSeen,
      confirmed: true,
    );
  }

  // 3. Daily data-quota alerts. A quota is not a unique plan, so only claim
  // the SMS benefit when every matching base plan agrees on it.
  final List<MapEntry<String, _QuotaReading>> quotaEntries =
      latestQuota.entries.toList()
        ..sort((MapEntry<String, _QuotaReading> a, MapEntry<String, _QuotaReading> b) =>
            b.value.receivedAt.compareTo(a.value.receivedAt));
  for (final MapEntry<String, _QuotaReading> entry in quotaEntries) {
    final String carrier = entry.key;
    final List<PlanCatalogEntry> candidates =
        catalog.baseByDailyData(carrier, entry.value.gb);
    if (candidates.isEmpty) continue;
    final Set<String> smsKinds = <String>{
      for (final PlanCatalogEntry p in candidates)
        '${p.hasFreeSms}:${p.smsPerDay ?? 0}:${p.smsTotal ?? 0}',
    };
    if (smsKinds.length != 1) continue;
    final PlanCatalogEntry sample = candidates.first;
    final String label = '$carrier ${_gbLabel(entry.value.gb)}/day plan';
    return SmsPlanAdvice(
      provider: carrier,
      planLabel: label,
      freeSms: sample.hasFreeSms,
      smsPerDay: sample.smsPerDay,
      smsTotal: sample.smsTotal,
      evidence: SmsPlanEvidence.quota,
      carriersSeen: List<String>.unmodifiable(carriersSeen),
      planConfirmed: false,
    );
  }

  // 4. Operator known, plan unknown.
  String? latestCarrier;
  int latestAt = -1;
  for (final _PlanMessage m in messages) {
    final String? c = m.carrier;
    if (c == null) continue;
    if (nowMs - m.receivedAt > carrierWindow) continue;
    if (m.receivedAt > latestAt) {
      latestAt = m.receivedAt;
      latestCarrier = c;
    }
  }
  if (latestCarrier != null) {
    return SmsPlanAdvice(
      provider: latestCarrier,
      evidence: SmsPlanEvidence.carrier,
      carriersSeen: List<String>.unmodifiable(carriersSeen),
    );
  }

  return SmsPlanAdvice(
    carriersSeen: List<String>.unmodifiable(carriersSeen),
  );
}
