/// The classifier: weighted evidence → category + confidence + why.
///
/// Ported from `smsgrid/rules.py`, which is the reference implementation and is
/// covered by 184 Python tests. The algorithm is deliberately identical: the
/// same rule table, the same weights, the same tie-break order, the same
/// confidence formula. `test/golden_test.dart` replays 110 messages through both
/// and fails on any category mismatch, so a port regression cannot pass quietly.
///
/// Two layers:
///  1. sender identity — a regex table of bank / courier / brand headers,
///  2. body evidence — weighted patterns for money, shipments, offers, spam,
///     chat, plus negations for phrasing that looks like a signal but is not
///     ("do not share this OTP" is what a real bank says).
///
/// User rules are evaluated first and override outright. A correction must beat
/// the shipped table, not merely compete with it — that is the whole point of
/// letting the UI teach the ruleset.
library;

import 'dart:convert';

/// The canonical five categories, in display order.
const List<String> kCategories = <String>[
  'personal',
  'transaction',
  'order',
  'promotion',
  'spam',
];

/// Tie-break order. Earlier wins, matching `config.TIE_ORDER`.
const List<String> kTieOrder = <String>[
  'transaction',
  'order',
  'spam',
  'promotion',
  'personal',
];

const double _kSenderBonus = 2.0;
const double _kUserRuleWeight = 9.0;
const double _kUserRuleConfidence = 0.94;
const double _kEmptyConfidence = 0.35;

/// Python's `round(x, n)` equivalent, good enough for the values we round.
double _round(double value, int places) {
  final double factor = _pow10(places);
  return (value * factor).roundToDouble() / factor;
}

double _pow10(int n) {
  double result = 1.0;
  for (int i = 0; i < n; i++) {
    result *= 10.0;
  }
  return result;
}

/// One compiled rule: a regex plus the category and weight it votes for.
class Rule {
  Rule({
    required this.pattern,
    required this.category,
    required this.weight,
    required this.kind,
    this.name,
  });

  final RegExp pattern;
  final String category;
  final double weight;
  final String kind; // sender | body | negation | user_sender | user_body
  final String? name;

  String get patternSource => pattern.pattern;

  /// Build from a raw JSON rule. Returns null when the regex will not compile,
  /// because one broken rule must not take the whole app down.
  static Rule? tryFrom(dynamic raw, String kind) {
    if (raw is! Map) return null;
    final Object? pattern = raw['pattern'];
    final Object? category = raw['category'];
    if (pattern is! String || category is! String) return null;
    try {
      return Rule(
        pattern: RegExp(pattern, caseSensitive: false),
        category: category,
        weight: _toDouble(raw['weight']) ?? 1.0,
        kind: kind,
        name: raw['name'] is String ? raw['name'] as String : null,
      );
    } on FormatException {
      return null;
    }
  }

  static double? _toDouble(Object? value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }
}

/// A user-defined rule, which wins over everything shipped.
class UserRule {
  const UserRule({
    required this.kind,
    required this.pattern,
    required this.category,
    this.weight,
  });

  final String kind; // sender | body
  final String pattern;
  final String category;
  final double? weight;

  Map<String, dynamic> toMap() => <String, dynamic>{
        'kind': kind,
        'pattern': pattern,
        'category': category,
        if (weight != null) 'weight': weight,
      };

  static UserRule? fromMap(Map<String, dynamic> raw) {
    final Object? kind = raw['kind'];
    final Object? pattern = raw['pattern'];
    final Object? category = raw['category'];
    if (pattern is! String || category is! String) return null;
    if (!kCategories.contains(category)) return null;
    return UserRule(
      kind: kind is String && kind == 'sender' ? 'sender' : 'body',
      pattern: pattern,
      category: category,
      weight: raw['weight'] is num ? (raw['weight'] as num).toDouble() : null,
    );
  }
}

/// One piece of evidence behind a decision, surfaced in the UI.
class Evidence {
  const Evidence({
    required this.category,
    required this.kind,
    required this.pattern,
    required this.weight,
    required this.match,
  });

  final String category;
  final String kind;
  final String pattern;
  final double weight;
  final String match;
}

/// The classifier's verdict.
class Classification {
  const Classification({
    required this.category,
    required this.confidence,
    required this.scores,
    required this.evidence,
    required this.reason,
  });

  final String category;
  final double confidence;
  final Map<String, double> scores;
  final List<Evidence> evidence;
  final String reason;

  /// True when the decision came from a user rule rather than the shipped table.
  bool get fromUserRule => evidence.any((Evidence e) => e.kind.startsWith('user_'));
}

/// The compiled rule table. Build once with [RulesEngine.fromJson] and reuse.
class RulesEngine {
  RulesEngine._({
    required List<Rule> senders,
    required List<Rule> body,
    required List<Rule> negations,
    required this.version,
  }) : _senders = senders, _body = body, _negations = negations;

  // Kept as private fields with named constructor params (readability at the
  // single call site beats the initializing-formal lint here).
  // ignore: prefer_initializing_formals
  final List<Rule> _senders;
  final List<Rule> _body;
  final List<Rule> _negations;
  final int version;

  /// Parse a rules document (`{"version":1,"senders":[...],...}`).
  factory RulesEngine.fromJson(Map<String, dynamic> json) {
    List<Rule> compile(String key, String kind) {
      final Object? items = json[key];
      if (items is! List) return <Rule>[];
      final List<Rule> out = <Rule>[];
      for (final dynamic raw in items) {
        final Rule? rule = Rule.tryFrom(raw, kind);
        if (rule != null) out.add(rule);
      }
      return out;
    }

    return RulesEngine._(
      senders: compile('senders', 'sender'),
      body: compile('body', 'body'),
      negations: compile('negations', 'negation'),
      version: json['version'] is num ? (json['version'] as num).toInt() : 1,
    );
  }

  /// Parse a raw JSON string (the bundled asset).
  factory RulesEngine.fromJsonString(String source) {
    final Object? decoded = jsonDecode(source);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('rules.json must be an object');
    }
    return RulesEngine.fromJson(decoded);
  }

  int get senderRuleCount => _senders.length;
  int get bodyRuleCount => _body.length;
  int get negationCount => _negations.length;

  /// Counts per category, for the Rules screen header.
  Map<String, int> get shippedCountsByCategory {
    final Map<String, int> counts = <String, int>{};
    for (final Rule rule in <Rule>[..._senders, ..._body]) {
      counts[rule.category] = (counts[rule.category] ?? 0) + 1;
    }
    return counts;
  }

  List<Rule> get senders => List<Rule>.unmodifiable(_senders);
  List<Rule> get bodyRules => List<Rule>.unmodifiable(_body);
  List<Rule> get negations => List<Rule>.unmodifiable(_negations);

  /// Classify one message. Never throws; empty input → personal @ 0.35.
  Classification classify(
    String senderText,
    String bodyText, {
    List<UserRule> userRules = const <UserRule>[],
  }) {
    final String sender = senderText.trim();
    final String body = bodyText;

    final Map<String, double> scores = <String, double>{
      for (final String c in kCategories) c: 0.0,
    };
    final List<Evidence> evidence = <Evidence>[];
    final List<String> reasons = <String>[];
    final List<Rule> userMatches = <Rule>[];

    // ---- layer 0: user rules (highest authority) ------------------------
    for (final UserRule raw in userRules) {
      final RegExp regExp;
      try {
        regExp = RegExp(raw.pattern, caseSensitive: false);
      } on FormatException {
        continue;
      }
      final String target = raw.kind == 'sender' ? sender : body;
      final RegExpMatch? match = regExp.firstMatch(target);
      if (match == null) continue;

      final double weight = (raw.weight ?? 0) != 0 ? raw.weight! : _kUserRuleWeight;
      scores[raw.category] =
          (scores[raw.category] ?? 0.0) + weight + (raw.kind == 'sender' ? _kSenderBonus : 0.0);
      final Rule rule = Rule(
        pattern: regExp,
        category: raw.category,
        weight: weight,
        kind: 'user_${raw.kind}',
      );
      userMatches.add(rule);
      evidence.add(Evidence(
        category: raw.category,
        kind: 'user_${raw.kind}',
        pattern: raw.pattern,
        weight: _round(weight, 2),
        match: match.group(0)!.substring(0, _cap(match.group(0)!.length, 80)),
      ));
      reasons.add('User rule /${raw.pattern}/ → ${raw.category}');
    }

    // ---- layer 1: sender identity ---------------------------------------
    String? senderCategory;
    for (final Rule rule in _senders) {
      final RegExpMatch? match = rule.pattern.firstMatch(sender);
      if (match == null) continue;
      scores[rule.category] = (scores[rule.category] ?? 0.0) + rule.weight + _kSenderBonus;
      evidence.add(Evidence(
        category: rule.category,
        kind: 'sender',
        pattern: rule.patternSource,
        weight: _round(rule.weight, 2),
        match: match.group(0)!.substring(0, _cap(match.group(0)!.length, 80)),
      ));
      reasons.add(
        'Sender $sender matches a ${rule.category} header (${rule.name ?? rule.category})',
      );
      senderCategory ??= rule.category;
      break; // first (most specific) sender rule wins
    }

    // ---- layer 2: body evidence -----------------------------------------
    for (final Rule rule in _body) {
      final RegExpMatch? match = rule.pattern.firstMatch(body);
      if (match == null) continue;
      scores[rule.category] = (scores[rule.category] ?? 0.0) + rule.weight;
      evidence.add(Evidence(
        category: rule.category,
        kind: 'body',
        pattern: rule.patternSource,
        weight: _round(rule.weight, 2),
        match: match.group(0)!.substring(0, _cap(match.group(0)!.length, 80)),
      ));
    }

    for (final Rule rule in _negations) {
      final RegExpMatch? match = rule.pattern.firstMatch(body);
      if (match == null) continue;
      scores[rule.category] = (scores[rule.category] ?? 0.0) + rule.weight; // negative
      evidence.add(Evidence(
        category: rule.category,
        kind: 'negation',
        pattern: rule.patternSource,
        weight: _round(rule.weight, 2),
        match: match.group(0)!.substring(0, _cap(match.group(0)!.length, 80)),
      ));
    }

    for (final String category in scores.keys.toList()) {
      if (scores[category]! < 0) scores[category] = 0.0;
    }

    // ---- decide ----------------------------------------------------------
    final String winner;
    final double confidence;
    final String reason;

    if (userMatches.isNotEmpty) {
      winner = _winner(<String, double>{
        for (final Rule rule in userMatches) rule.category: rule.weight,
      });
      if ((scores[winner] ?? 0.0) <= 0) scores[winner] = _kUserRuleWeight;
      confidence = _kUserRuleConfidence;
      reason = reasons.take(3).join('; ');
    } else if (scores.values.any((double v) => v != 0.0)) {
      winner = _winner(scores);
      final List<double> ranked = scores.values.toList()..sort((double a, double b) => b.compareTo(a));
      final double margin = ranked[0] - (ranked.length > 1 ? ranked[1] : 0.0);
      double computed = 0.5 + 0.08 * margin + 0.02 * scores[winner]!;
      if (computed > 0.99) computed = 0.99;
      if (senderCategory == winner && computed < 0.9) computed = 0.9;
      confidence = computed;
      reason = reasons.isNotEmpty ? reasons.join('; ') : 'Body weights favour $winner';
    } else {
      winner = 'personal';
      confidence = _kEmptyConfidence;
      reason = 'No sender or body evidence — treated as personal';
    }

    final double clamped = confidence < 0.0 ? 0.0 : (confidence > 0.99 ? 0.99 : confidence);

    return Classification(
      category: winner,
      confidence: _round(clamped, 4),
      scores: <String, double>{
        for (final MapEntry<String, double> e in scores.entries) e.key: _round(e.value, 3),
      },
      evidence: evidence,
      reason: reason,
    );
  }

  int _cap(int value, int max) => value > max ? max : value;

  /// Highest score, ties broken by [kTieOrder]. Strict `>` preserves priority.
  String _winner(Map<String, double> scores) {
    String? best;
    double bestScore = 0;
    for (final String category in kTieOrder) {
      final double score = scores[category] ?? 0.0;
      if (best == null || score > bestScore) {
        best = category;
        bestScore = score;
      }
    }
    return best ?? 'personal';
  }
}
