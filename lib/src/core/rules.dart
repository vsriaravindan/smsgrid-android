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
    this.generic = false,
  });

  final RegExp pattern;
  final String category;
  final double weight;
  final String kind; // sender | body | negation | user_sender | user_body
  final String? name;

  /// True for a structural catch-all (`^[A-Z]{2}-[A-Z0-9]{4,8}$`), which exists
  /// to say "an unrecognised short code is marketing, not a person".
  ///
  /// Such a rule is only ever tried against the *raw* header. The lookup that
  /// strips the operator's category letter exists so a real bank header
  /// (`JM-KOTAKD-S`) reaches its brand rule; if a catch-all were also allowed to
  /// match the stripped form it would start claiming every unknown brand's `-T`
  /// alerts as promotion, which is the failure the stripping was added to fix.
  final bool generic;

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
        generic: raw['generic'] == true,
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
    this.fromUserRule = false,
  });

  final String category;
  final double confidence;
  final Map<String, double> scores;
  final List<Evidence> evidence;
  final String reason;

  /// True when a user rule *decided* the category, not merely matched one.
  ///
  /// The old getter scanned the evidence for a `user_` entry, which reported
  /// "a user rule was in the room" — including when it lost to stronger body
  /// evidence, or when a negative weight had been clamped away.
  final bool fromUserRule;
}

/// The compiled rule table. Build once with [RulesEngine.fromJson] and reuse.
class RulesEngine {
  // The initialising-formal lint wants `this._senders`, which a private field
  // cannot be as a named parameter on a public constructor.
  // ignore_for_file: prefer_initializing_formals
  RulesEngine._({
    required List<Rule> senders,
    required List<Rule> body,
    required List<Rule> negations,
    required this.version,
  }) : _senders = senders, _body = body, _negations = negations;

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

  /// Compiled user-rule patterns, keyed by source.
  ///
  /// A sweep classifies every message in the inbox, and the user-rule list is
  /// re-read once per sweep, so compiling each pattern inside [classify] cost
  /// `messages × user rules` regex compilations per sync. Compiling is the
  /// expensive part; matching is not. A pattern's compiled form never changes,
  /// so the cache never needs invalidating — deleting a rule just leaves an
  /// unused entry behind.
  final Map<String, RegExp?> _userPatternCache = <String, RegExp?>{};

  RegExp? _userPattern(String source) {
    if (_userPatternCache.containsKey(source)) return _userPatternCache[source];
    RegExp? compiled;
    try {
      compiled = RegExp(source, caseSensitive: false);
    } on FormatException {
      compiled = null;
    }
    _userPatternCache[source] = compiled;
    return compiled;
  }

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
    String? userWinner;

    // ---- layer 0: user rules (highest authority) ------------------------
    for (final UserRule raw in userRules) {
      final RegExp? regExp = _userPattern(raw.pattern);
      if (regExp == null) continue;
      final String target = raw.kind == 'sender' ? sender : body;
      final RegExpMatch? match = regExp.firstMatch(target);
      if (match == null) continue;

      // A non-positive weight is nonsense (it would subtract from the category
      // it is supposed to select), so it falls back to the default rather than
      // producing a 94%-confident verdict for whichever category happens to sort
      // first in the tie order.
      final double declared = raw.weight ?? 0;
      final double weight = declared > 0 ? declared : _kUserRuleWeight;
      final double bonus = raw.kind == 'sender' ? _kSenderBonus : 0.0;
      scores[raw.category] = (scores[raw.category] ?? 0.0) + weight + bonus;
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
        weight: _round(weight + bonus, 2),
        match: match.group(0)!.substring(0, _cap(match.group(0)!.length, 80)),
      ));
      reasons.add('User rule /${raw.pattern}/ → ${raw.category}');
      // The caller supplies rules most-recent-first, so the first match is the
      // user's latest opinion. Ranking the matched categories by kTieOrder
      // instead meant a correction *back* to Personal could never win a tie.
      userWinner ??= raw.category;
    }

    // ---- layer 1: sender identity ---------------------------------------
    //
    // Every matching sender rule is considered and the heaviest wins, rather than
    // taking the first in file order. The table is ordered specific-to-generic
    // and its last entries are structural catch-alls (`^[A-Z]{2}-[A-Z0-9]{4,8}$`
    // → promotion, weight 2.0); with first-match-wins, whether a bank's OTP was
    // read as a transaction or as marketing depended on where a line sat in a
    // JSON file, and any header variant outside the hand-written list silently
    // fell through to the catch-all. Weight is the table's own statement of
    // specificity, so it is what should decide.
    //
    // The address a rule is tested against is not the raw header. A real DLT
    // header carries a *category letter* after the brand — `JM-KOTAKD-S`,
    // `VA-SLCBNK-S`, `AX-ICICIT-S` — and every rule in the table was written
    // `^[A-Z]{2}-KOTAKB$`, so on a real phone **no bank rule ever matched at
    // all**. Measured on the owner's 3,265 messages: all 26 bank messages in the
    // spam folder, including "Wrong MPIN entered for Kotak811 App login", were
    // classified from body words alone because sender identity was silent. The
    // fix is to test the header with the category letter removed as well as the
    // raw form, so the shipping table and any user rule see the brand.
    final List<String> senderCandidates = _senderCandidates(sender);
    String? senderCategory;
    Rule? senderRule;
    RegExpMatch? senderMatch;
    for (final Rule rule in _senders) {
      // A catch-all speaks only about the header as it really arrived, never
      // about the brand we stripped the operator's category letter from.
      final List<String> candidates =
          rule.generic ? <String>[sender.trim()] : senderCandidates;
      for (final String candidate in candidates) {
        final RegExpMatch? match = rule.pattern.firstMatch(candidate);
        if (match == null) continue;
        if (senderRule == null || rule.weight > senderRule.weight) {
          senderRule = rule;
          senderMatch = match;
          senderCategory = rule.category;
        }
        break;
      }
    }
    final String? senderName = senderCategory;
    if (senderRule != null && senderMatch != null && senderName != null) {
      scores[senderName] = (scores[senderName] ?? 0.0) + senderRule.weight + _kSenderBonus;
      final String matched = senderMatch.group(0)!;
      evidence.add(Evidence(
        category: senderName,
        kind: 'sender',
        pattern: senderRule.patternSource,
        weight: _round(senderRule.weight + _kSenderBonus, 2),
        match: matched.substring(0, _cap(matched.length, 80)),
      ));
      reasons.add(
        'Sender $sender matches a $senderName header (${senderRule.name ?? senderName})',
      );
    }

    // ---- layer 1b: the operator's own DLT category letter ----------------
    //
    // TRAI's DLT headers end in the sender's registered category: `-P` is
    // promotional, and the operator has already classified the message. Before
    // this, a bank's `-P` header matched no sender rule (candidates for `-P`
    // are the raw header only, so bank offers never become transactions), yet
    // the body's amount/card words still scored transaction 3–7 and turned
    // ICICI loan offers, RBL credit-line ads and MobiKwik cashback offers into
    // "transaction", while a promo with no known keywords fell through to
    // "personal". A `-P` header is a promotion vote, and transaction body words
    // on a promotional header are read as offer copy, not as a movement.
    final bool promoHeader = _dltCategoryLetter(sender) == 'P';
    if (promoHeader) {
      scores['promotion'] = (scores['promotion'] ?? 0.0) + 4.0;
      evidence.add(const Evidence(
        category: 'promotion',
        kind: 'sender',
        pattern: '-P DLT category',
        weight: 4.0,
        match: '-P',
      ));
      reasons.add('Sender header -P is registered as promotional by the operator');
    }

    // ---- layer 2: body evidence -----------------------------------------
    for (final Rule rule in _body) {
      if (promoHeader && rule.category == 'transaction') continue;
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

    if (userMatches.isNotEmpty && userWinner != null) {
      winner = userWinner;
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
      fromUserRule: userMatches.isNotEmpty && userWinner != null && winner == userWinner,
      scores: <String, double>{
        for (final MapEntry<String, double> e in scores.entries) e.key: _round(e.value, 3),
      },
      evidence: evidence,
      reason: reason,
    );
  }

  int _cap(int value, int max) => value > max ? max : value;

  /// The spellings of a sender address a rule may match.
  ///
  /// A real DLT header is `XX-BRAND-C`: route, brand, and the *category* the
  /// operator assigned. The shipped table is written against `XX-BRAND`, because
  /// the brand is what identifies the sender — so the raw header has to be
  /// reduced to its brand before a rule is tried, or nothing matches.
  ///
  /// `-P` is the one case that is deliberately *not* reduced. The operator has
  /// declared that header promotional, and the analysis of the owner's corpus is
  /// explicit that merging a bank's marketing into its alert thread buries a
  /// payment notification under cashback offers. So a `-P` header gets no sender
  /// vote at all and is classified on its body, which is what "promotional" means
  /// here. `-T` (transactional) and `-S` (service) keep the brand lookup: a bank's
  /// service header is where "Wrong MPIN entered" arrives.
  /// The DLT category letter at the end of a header (`-P`, `-S`, `-T`, `-G`),
  /// upper-cased, or null when the address is not a DLT header.
  static String? _dltCategoryLetter(String sender) {
    final RegExpMatch? m = RegExp(r'^[A-Za-z]{2}-[A-Za-z0-9._&]+-([A-Za-z])$')
        .firstMatch(sender.trim());
    return m?.group(1)?.toUpperCase();
  }

  static List<String> _senderCandidates(String sender) {
    final String raw = sender.trim();
    final RegExpMatch? dlt =
        RegExp(r'^([A-Za-z]{2})-([A-Za-z0-9._&]+)-([A-Za-z])$').firstMatch(raw);
    if (dlt == null) return <String>[raw];
    final String letter = dlt.group(3)!.toUpperCase();
    if (letter == 'P') return <String>[raw];
    final String brand = dlt.group(2)!;
    return <String>['${dlt.group(1)}-$brand', brand];
  }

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
    if (best == null || bestScore <= 0) return 'personal';
    return best;
  }
}
