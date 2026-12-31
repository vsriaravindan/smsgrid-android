/// Entity extraction from Indian transactional SMS.
///
/// Money events live in `money.dart`: they need instrument-aware parsing (credit
/// card vs debit card vs wallet vs account) and three separate numbers (amount,
/// balance, available limit) that this file has no business knowing about. This
/// file owns codes, reminders and deliveries, and re-exports `Transaction` so
/// callers keep a single import.
///
/// Ported from `smsgrid/extract.py`. `extract()` returns the four entity
/// families the contract defines — codes, transaction, reminder, delivery — and
/// never throws: every detector is individually guarded so one malformed SMS
/// degrades that family to null instead of breaking ingest.
///
/// Design notes carried over from the reference:
///  * Amounts are chosen by proximity to the debit/credit verb, and any amount
///    inside an "Avl Bal" clause is excluded — that is the balance, not the move.
///  * 4–8 digit codes are only accepted next to OTP-ish language, so years,
///    amounts, reference numbers and account tails don't leak in.
///  * Dates accept the Indian SMS conventions (dd-mm-yyyy, 15 Dec 2026, Dec 15,
///    tomorrow) and are interpreted as UTC for determinism.
library;

import 'money.dart';

export 'money.dart' show Transaction, merchantCategory;

// ---------------------------------------------------------------------------
// shared regex helpers
// ---------------------------------------------------------------------------

final RegExp _pnrRe = RegExp(
  r'\b(?:pnr|pnp)\s*(?:no\.?|number)?\s*[-:#.]?\s*([0-9]{8,12}|[A-Z]{2,3}[0-9]{6,8})\b',
  caseSensitive: false,
);

// ---------------------------------------------------------------------------
// dates
// ---------------------------------------------------------------------------

const Map<String, int> _months = <String, int>{
  'jan': 1, 'january': 1, 'feb': 2, 'february': 2, 'mar': 3, 'march': 3,
  'apr': 4, 'april': 4, 'may': 5, 'jun': 6, 'june': 6, 'jul': 7, 'july': 7,
  'aug': 8, 'august': 8, 'sep': 9, 'sept': 9, 'september': 9, 'oct': 10,
  'october': 10, 'nov': 11, 'november': 11, 'dec': 12, 'december': 12,
};

/// Longest-first so "sept" wins over "sep" and "january" over "jan".
final String _monthAlt = (_months.keys.toList()
      ..sort((String a, String b) => b.length.compareTo(a.length)))
    .join('|');

final RegExp _dMyRe = RegExp(
  r'\b(\d{1,2})(?:st|nd|rd|th)?[\s\-/.](' + _monthAlt + r')\.?[\s,\-/.]*(\d{4})\b',
  caseSensitive: false,
);
// "01-Dec-26" — two-digit years appear constantly in bank SMS; restrict to
// 19xx/20xx-sized prefixes and refuse to swallow a clock time ("20 Dec 19:20").
final RegExp _dMyYyRe = RegExp(
  r'\b(\d{1,2})(?:st|nd|rd|th)?[\s\-/.](' + _monthAlt + r')\.?[\s,\-/.]*((?:19|20)\d{2}|\d{2})(?![\d:])',
  caseSensitive: false,
);
final RegExp _myDRe = RegExp(
  r'\b(' + _monthAlt + r')\.?[\s\-/.]*(\d{1,2})(?:st|nd|rd|th)?[\s,\-/.]*(\d{4})?\b',
  caseSensitive: false,
);
// "20 Dec at 19:20", "due 5th Jan" — day+month with no year at all.
final RegExp _dMyBareRe = RegExp(
  r'\b(\d{1,2})(?:st|nd|rd|th)?[\s\-/.]?(' + _monthAlt + r')\b',
  caseSensitive: false,
);
final RegExp _numericDateRe = RegExp(r'\b(\d{1,2})[-/.](\d{1,2})[-/.](\d{2,4})\b');
final RegExp _relativeRe = RegExp(
  r'\b(today|tonight|tomorrow|tmrw|day after tomorrow)\b',
  caseSensitive: false,
);
final RegExp _timeRe = RegExp(
  r'\b(\d{1,2})(?:[:.](\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)?\b',
  caseSensitive: false,
);
final RegExp _timeHrsRe = RegExp(r'\b(\d{1,2}):(\d{2})\s*(?:hrs|h|hr)?\b', caseSensitive: false);

bool _validDate(int y, int mo, int d) {
  if (mo < 1 || mo > 12) return false;
  if (d < 1) return false;
  final List<int> days = <int>[31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  int max = days[mo - 1];
  if (mo == 2 && ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0)) max = 29;
  return d <= max;
}

/// Indian SMS print wall-clock time in IST (UTC+5:30). Parsing it as UTC put
/// every 13:00 train at 18:30 on an Indian phone and every 00:30 delivery on
/// the previous day; the epoch stored is therefore the true instant of the IST
/// time the message printed. Deterministic on every device and timezone.
const int kIstOffsetMs = 330 * 60 * 1000;

int _istEpoch(int y, int mo, int d, int hh, int mm) =>
    DateTime.utc(y, mo, d, hh, mm).millisecondsSinceEpoch - kIstOffsetMs;

/// The IST civil date/time of an epoch instant, as UTC fields (for labels).
DateTime istWallClock(int epochMs) => DateTime.fromMillisecondsSinceEpoch(
      epochMs + kIstOffsetMs,
      isUtc: true,
    );

/// Python's `_mk` — an IST wall time converted to epoch ms, or null invalid.
int? _mk(int y, int mo, int d, [int hh = 9, int mm = 0]) {
  if (!_validDate(y, mo, d)) return null;
  if (hh < 0 || hh > 23 || mm < 0 || mm > 59) return null;
  return _istEpoch(y, mo, d, hh, mm);
}

int _resolveYear(int month, int day, DateTime now, String bias) {
  final DateTime ist = istWallClock(now.millisecondsSinceEpoch);
  int year = ist.year;
  if (!_validDate(year, month, day)) return year;
  final DateTime candidate = DateTime.utc(year, month, day);
  final DateTime today = DateTime.utc(ist.year, ist.month, ist.day);
  if (bias == 'past') {
    if (candidate.isAfter(today)) year -= 1;
    return year;
  }
  if (candidate.isBefore(today.subtract(const Duration(days: 1)))) year += 1;
  return year;
}

List<int>? _findTime(String text, int after, [int window = 48]) {
  if (after < 0) after = 0;
  if (after > text.length) return null;
  final int stop = (after + window) > text.length ? text.length : after + window;
  final String chunk = text.substring(after, stop);

  final RegExpMatch? hrs = _timeHrsRe.firstMatch(chunk);
  if (hrs != null) {
    final int hh = int.parse(hrs.group(1)!);
    final int mm = int.parse(hrs.group(2)!);
    if (hh >= 0 && hh < 24 && mm >= 0 && mm < 60) return <int>[hh, mm];
  }
  for (final RegExpMatch m in _timeRe.allMatches(chunk)) {
    int hh = int.parse(m.group(1)!);
    final int mm = m.group(2) != null ? int.parse(m.group(2)!) : 0;
    final String mer = (m.group(3) ?? '').toLowerCase().replaceAll('.', '');
    if (mer == 'pm' && hh < 12) {
      hh += 12;
    } else if (mer == 'am' && hh == 12) {
      hh = 0;
    } else if (mer.isEmpty && !(hh >= 0 && hh <= 23)) {
      continue;
    }
    if (hh >= 0 && hh <= 23 && mm >= 0 && mm <= 59) return <int>[hh, mm];
  }
  return null;
}

/// First date mentioned in [text] as epoch ms, or null.
///
/// [bias] picks the year for year-less dates: `future` for due dates, `past`
/// for transaction timestamps (a bank SMS always describes the past).
int? parseDate(String text, {DateTime? now, String bias = 'future'}) {
  if (text.isEmpty) return null;
  final DateTime refUtc = now ?? DateTime.now().toUtc();
  final DateTime ref = istWallClock(refUtc.millisecondsSinceEpoch);

  final RegExpMatch? numeric = _numericDateRe.firstMatch(text);
  if (numeric != null) {
    final int a = int.parse(numeric.group(1)!);
    final int b = int.parse(numeric.group(2)!);
    final String y = numeric.group(3)!;
    final int year = int.parse(y) + (y.length == 2 ? 2000 : 0);
    int day;
    int month;
    if (a > 12 && b <= 12) {
      day = a;
      month = b;
    } else if (b > 12 && a <= 12) {
      day = b;
      month = a;
    } else {
      day = a;
      month = b; // Indian default is dd-mm
    }
    final List<int>? tm = _findTime(text, numeric.end);
    return _mk(year, month, day, tm?[0] ?? 9, tm?[1] ?? 0);
  }

  for (final List<Object> pair in <List<Object>>[
    <Object>[_dMyRe, 'dmy'],
    <Object>[_dMyYyRe, 'dmy'],
    <Object>[_myDRe, 'mdy'],
  ]) {
    final RegExp regex = pair[0] as RegExp;
    final String order = pair[1] as String;
    final RegExpMatch? m = regex.firstMatch(text);
    if (m == null) continue;
    int day;
    String monthWord;
    String? year;
    if (order == 'dmy') {
      day = int.parse(m.group(1)!);
      monthWord = m.group(2)!;
      year = m.group(3);
    } else {
      monthWord = m.group(1)!;
      day = int.parse(m.group(2)!);
      year = m.group(3);
    }
    final int? month = _months[monthWord.toLowerCase()];
    if (month == null) continue;
    int resolved;
    if (year != null && year.isNotEmpty) {
      if (year.length == 2) {
        resolved = int.parse(year) < 70 ? 2000 + int.parse(year) : 1900 + int.parse(year);
      } else {
        resolved = int.parse(year);
      }
    } else {
      resolved = _resolveYear(month, day, ref, bias);
    }
    final List<int>? tm = _findTime(text, m.end);
    return _mk(resolved, month, day, tm?[0] ?? 9, tm?[1] ?? 0);
  }

  final RegExpMatch? bare = _dMyBareRe.firstMatch(text);
  if (bare != null) {
    final int day = int.parse(bare.group(1)!);
    final int? month = _months[bare.group(2)!.toLowerCase()];
    if (month != null) {
      final int resolved = _resolveYear(month, day, ref, bias);
      final List<int>? tm = _findTime(text, bare.end);
      return _mk(resolved, month, day, tm?[0] ?? 9, tm?[1] ?? 0);
    }
  }

  final RegExpMatch? rel = _relativeRe.firstMatch(text);
  if (rel != null) {
    final String word = rel.group(1)!.toLowerCase();
    DateTime base = ref;
    if (word == 'tomorrow' || word == 'tmrw') {
      base = ref.add(const Duration(days: 1));
    } else if (word == 'day after tomorrow') {
      base = ref.add(const Duration(days: 2));
    }
    final List<int>? tm = _findTime(text, rel.end);
    return _mk(base.year, base.month, base.day, tm?[0] ?? 9, tm?[1] ?? 0);
  }

  return null;
}

final RegExp _durationRe = RegExp(
  r'\b(?:valid(?:\s+for)?|expir(?:es|y|ing)|within)\s*(?:in|:)?\s*'
  r'(\d{1,3})\s*(sec(?:ond)?s?|min(?:ute)?s?|hrs?|hours?)\b',
  caseSensitive: false,
);

/// "valid for 10 minutes" / "expires in 5 mins" / "valid for 2 hrs".
int? parseDurationMs(String text) {
  final RegExpMatch? m = _durationRe.firstMatch(text);
  if (m == null) return null;
  final int n = int.parse(m.group(1)!);
  final String unit = m.group(2)!.toLowerCase();
  if (unit.startsWith('sec')) return n * 1000;
  if (unit.startsWith('min')) return n * 60000;
  return n * 3600000;
}

// ---------------------------------------------------------------------------
// codes / OTPs
// ---------------------------------------------------------------------------

final RegExp _otpContext = RegExp(
  r'\b(?:otp|o\.t\.p|one[\s-]?time[\s-]?(?:pass(?:word|code)?|password)|'
  r'verification code|verification number|security code|passcode|auth(?:entication)? code|'
  // A bare "password" is a context word because banks write the code *first*:
  // "<#> DON'T SHARE: 6686 is the Password for your Ola Cabs Account". Without
  // it the digit sits outside every window and no code is extracted at all.
  r'password|'
  r'code)\b',
  caseSensitive: false,
);
final RegExp _codeRe = RegExp(r'(?<![A-Za-z0-9])([0-9]{4,8})(?![A-Za-z0-9])');
final RegExp _purposeLogin = RegExp(
  r'\b(?:log\s?in|login|sign\s?in|signin|account access|net\s?banking)\b',
  caseSensitive: false,
);
final RegExp _purposePayment = RegExp(
  r'\b(?:payment|pay|transaction|txn|upi|card|debit|transfer|mandate)\b',
  caseSensitive: false,
);
final RegExp _purposeVerify = RegExp(
  r'\b(?:verif(?:y|ication)|kyc|confirm|registration|register|activate)\b',
  caseSensitive: false,
);

final Set<String> _yearLike = <String>{
  for (int y = 1990; y <= 2100; y++) y.toString(),
};

bool _codeIsPlausible(String token, String text, int start, int end) {
  if (_yearLike.contains(token)) return false;
  final String before = text.substring(start - 6 < 0 ? 0 : start - 6, start);
  final int afterEnd = end + 4 > text.length ? text.length : end + 4;
  final String after = text.substring(end, afterEnd);
  if (_moneyBeforeCodeRe.hasMatch(before)) return false;
  if (_decimalAfterCodeRe.hasMatch(after)) return false; // money with decimals
  if (_accountBeforeCodeRe.hasMatch(before)) return false; // account tail
  return true;
}

/// Bodies shaped like a scam lure: an offer of money or a threat of closure,
/// plus a demand to hand something over.
///
/// This is deliberately *not* "everything the classifier called spam". Urgency
/// and the category are independent axes — the owner's corpus has OTPs filed
/// under transaction, order, promotion and spam alike — and gating code
/// extraction on the category meant a real OTP from a sender the classifier
/// happened to dislike produced no `codes` row at all, so it could never rank
/// critical. What actually must not happen is offering a copy-able code out of a
/// message that is trying to steal one, and that is a property of the words, not
/// of the category.
final List<RegExp> _scamLures = <RegExp>[
  RegExp(r'\b(?:you have won|you won|congratulations you|winner|lucky draw|lottery|jackpot|prize money)\b',
      caseSensitive: false),
  RegExp(r'\b(?:claim|verify)\b.{0,40}\b(?:code|prize|reward)\b', caseSensitive: false),
  RegExp(r'\b(?:kyc|pan)\b.{0,60}\b(?:blocked|suspend|expire|pending)\b', caseSensitive: false),
  // A demand to hand a code over. The lookbehinds matter: "DO NOT SHARE this
  // OTP" is a bank protecting the owner, and matching it as a lure was hiding
  // every genuine bank OTP from the code banner — the exact opposite of the job.
  RegExp(
      r"""(?<!do not )(?<!don't )(?<!never )(?<!not to )\b(?:share|send)\s+(?:the\s+|your\s+|this\s+)?(?:otp|pin|password|code)\b""",
      caseSensitive: false),
];

/// True when [body] reads as an attempt to obtain a code rather than to deliver
/// one. Used to keep a scam's digits out of the copyable-code banner.
bool looksLikeScam(String body) {
  if (body.isEmpty) return false;
  int hits = 0;
  for (final RegExp lure in _scamLures) {
    if (lure.hasMatch(body)) hits++;
  }
  return hits > 0;
}

/// OTP-ish codes with purpose and expiry.
///
/// A code is extracted whenever the message carries one — *including* from a
/// message the classifier filed as spam, because urgency and category are
/// independent axes (the owner's corpus files OTPs under transaction, order,
/// promotion and spam alike) and gating on the category meant a real OTP from a
/// sender the classifier disliked produced no `codes` row at all, so it could
/// never rank critical. What must not happen is offering a copyable code out of a
/// message that is trying to steal one, and that needs both signals: the message
/// reads as a scam lure *and* the classifier already considers it spam.
///
/// Both, not either: Amazon's "Share the OTP only at the time of delivery" is a
/// delivery OTP the owner must be able to copy, and it names sharing without
/// being theft.
List<CodeEntity> extractCodes(String body, {required int nowMs, String? category}) {
  if (body.isEmpty) return <CodeEntity>[];
  if (category == 'spam' && looksLikeScam(body)) return <CodeEntity>[];
  final List<RegExpMatch> contexts = _otpContext.allMatches(body).toList();
  if (contexts.isEmpty) return <CodeEntity>[];

  final int? duration = parseDurationMs(body);
  final List<CodeEntity> found = <CodeEntity>[];
  final Set<String> seen = <String>{};

  for (final RegExpMatch ctx in contexts) {
    final int winAStart = ctx.end;
    final int winAEnd = ctx.end + 40 > body.length ? body.length : ctx.end + 40;
    final int winBStart = ctx.start - 40 < 0 ? 0 : ctx.start - 40;
    final List<List<int>> windows = <List<int>>[
      <int>[winAStart, winAEnd],
      <int>[winBStart, ctx.start],
    ];
    for (final List<int> win in windows) {
      bool added = false;
      final String chunk = body.substring(win[0], win[1]);
      for (final RegExpMatch m in _codeRe.allMatches(chunk)) {
        final String token = m.group(1)!;
        // Lookarounds are zero-width, so the whole match is group 1.
        final int absStart = win[0] + m.start;
        final int absEnd = win[0] + m.end;
        if (!_codeIsPlausible(token, body, absStart, absEnd)) continue;
        // A bare "code" keyword is weaker: require a 4- or 6-digit token.
        if (ctx.group(0)!.toLowerCase() == 'code' && token.length != 4 && token.length != 6) {
          continue;
        }
        if (seen.contains(token)) continue;
        seen.add(token);

        String purpose = 'otp';
        final int ctxStart = ctx.start - 80 < 0 ? 0 : ctx.start - 80;
        final int ctxEnd = ctx.end + 80 > body.length ? body.length : ctx.end + 80;
        final String windowText = body.substring(ctxStart, ctxEnd);
        if (_purposeLogin.hasMatch(windowText)) {
          purpose = 'login';
        } else if (_purposePayment.hasMatch(windowText)) {
          purpose = 'payment';
        } else if (_purposeVerify.hasMatch(windowText)) {
          purpose = 'verification';
        }

        int expires;
        if (duration != null) {
          expires = nowMs + duration;
        } else {
          final int nearEnd = ctx.end + 120 > body.length ? body.length : ctx.end + 120;
          final int? clock = _validUntilClock(body.substring(ctx.end, nearEnd), nowMs);
          expires = clock ?? nowMs + 10 * 60000;
        }
        found.add(CodeEntity(
          code: token,
          purpose: purpose,
          expiresAt: expires,
          confidence: token.length == 6 ? 0.95 : 0.85,
        ));
        added = true;
        break;
      }
      // The reference breaks out of the window loop once this context yielded
      // a code, so the "before" window is not also scanned.
      if (added) break;
    }
  }
  return found.length > 2 ? found.sublist(0, 2) : found;
}

final RegExp _validUntilRe = RegExp(
  r'\b(?:valid\s*(?:till|until|upto|up to)|expires?\s*(?:at|by))\s*'
  r'(\d{1,2})[:.](\d{2})\s*(am|pm)?',
  caseSensitive: false,
);

/// 'valid till 9:45 pm' → today (or tomorrow) at that clock time.
int? _validUntilClock(String text, int nowMs) {
  final RegExpMatch? m = _validUntilRe.firstMatch(text);
  if (m == null) return null;
  int hh = int.parse(m.group(1)!);
  final int mm = int.parse(m.group(2)!);
  final String mer = (m.group(3) ?? '').toLowerCase();
  if (mer == 'pm' && hh < 12) {
    hh += 12;
  } else if (mer == 'am' && hh == 12) {
    hh = 0;
  }
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  DateTime target = DateTime.utc(now.year, now.month, now.day, hh, mm);
  if (target.isBefore(now)) target = target.add(const Duration(days: 1));
  return target.millisecondsSinceEpoch;
}

// ---------------------------------------------------------------------------
// reminders
// ---------------------------------------------------------------------------

/// Language that names a payment obligation (not a shop discount "on a bill").
///
/// The old table included bare "bill of"/"bill amount", which turned every BATA
/// and MobiKwik advertisement ("300 OFF on min bill of 2000 ... till 06 June")
/// into a pending bill. A reminder requires an obligation phrase; the noun and
/// amount checks below still decide whether it is real.
final RegExp _billWords = RegExp(
  r'(?:is\s+due|are\s+due|was\s+due|were\s+due|due\s+(?:on|by|date|now|soon)|'
  r'payment\s+due|total\s+(?:amount\s+)?due|minimum\s+(?:amount\s+)?due|'
  r'statement\s+due|recharge\s+due|install?ment\s+due|emi\s+due|premium\s+due|'
  r'pay\s+by|pay\s+before|pay\s+[^.\n]{0,25}\bbefore\b|last\s+day|last\s+date|'
  r'please\s+pay\s+the\s+dues|due\s+for\s+payment|'
  r'remaining\s+(?:bill\s+)?amount[^.\n]{0,30}\bdue\b)',
  caseSensitive: false,
);

/// A promotional bill nudge is not the owner's obligation.
final RegExp _promoBillRe = RegExp(
  r'\b(?:cashback|cash\s?back|coupon|use\s+code|promo|discount|flat\s+\d+|'
  r'off\s+on|off\b|sale|offer|rewards?|shop\b|t&c)\b',
  caseSensitive: false,
);

/// A refund notification restates a bill; it is not a bill to pay.
final RegExp _refundBillRe = RegExp(
  r'\b(?:refund|reversal|cashback)\b[^.\n]{0,80}\b(?:credited|received|processed)\b|'
  r'\brevised\s+total\s+due\b',
  caseSensitive: false,
);

/// A ticket reminder needs an actual carrier.
///
/// The trigger used to be `pnr|train|flight|bus|...`, so any chat that mentioned a
/// PNR — "Got the tickets. PNR is 4512879032" — became a travel reminder with a
/// due date invented from an unrelated number in the sentence. Requiring a
/// carrier word is the difference between a booking and a friend texting you.
final RegExp _carrierWords = RegExp(
  // Brand names, not just transport nouns: "AbhiBus" has no standalone "bus"
  // token, so a list that only knows the word "bus" missed the booking entirely and
  // it fell through to the appointment branch on the words "booking confirmed".
  r'\b(?:train|flight|bus|boarding|coach|irctc|ir-?cris|railone|indigo|vistara|'
  r'spicejet|akasa|redbus|abhibus|makemytrip|goibibo|ixigo|cleartrip|yatra|'
  r'easemytrip|confirmtkt|air\s?india|railway|airlines)\b',
  caseSensitive: false,
);

/// Messages that mention trains/IRCTC but are not a journey to attend.
final RegExp _travelNoiseRe = RegExp(
  r'\b(?:cancell?ed|cancel|refund(?:ed)?|insurance|policy|premium|parcel|prr\s*(?:no\.?|number)?|'
  r'packages?\s+booked|pkgs?|food\s+menu|password|failed|declined|spent|debited|'
  r'credited|unable|authorisation\s+to\s+travel)\b|'
  r'\bdue\s+to\b',
  caseSensitive: false,
);

/// Language that actually names a bill. Used to reject "your KYC is due".
final RegExp _billNounRe = RegExp(
  // Deliberately excludes the bare word "due": it is the trigger, not the noun,
  // and including it let "your KYC is due for renewal" pass as a bill.
  r'\b(?:bill|statement|invoice|premium|emi|installment|instalment|recharge|'
  r'minimum due|total due|credit card|loan)\b',
  caseSensitive: false,
);
final RegExp _apptWords = RegExp(
  r'\b(?:appointment|consultation|slot|booking\s+(?:confirmed|for)|doctor|'
  r'demo|meeting|visit\s+scheduled)\b',
  caseSensitive: false,
);

String _commas(num value) {
  final String plain = value.round().toString();
  final StringBuffer out = StringBuffer();
  final int len = plain.length;
  for (int i = 0; i < len; i++) {
    if (i > 0 && (len - i) % 3 == 0) out.write(',');
    out.write(plain[i]);
  }
  return out.toString();
}

/// Known bill issuers, longest/most specific first. The old regex captured the
/// two words immediately before "Credit Card", so "Pay ICICI Credit card bill"
/// became issuer "Pay ICICI", "IDFC FIRST Bank Credit Card" became "FIRST Bank",
/// and the same card statement produced three separate reminders. Naming the
/// institution directly gives one stable issuer for every relayer's wording.
final List<(RegExp, String)> _knownIssuers = <(RegExp, String)>[
  (RegExp(r'\bidfc\s+first\b', caseSensitive: false), 'IDFC FIRST Bank'),
  (RegExp(r'\bamazon\s+pay\s+icici\b', caseSensitive: false), 'ICICI Bank'),
  (RegExp(r'\bstandard\s+chartered\b', caseSensitive: false), 'Standard Chartered'),
  (RegExp(r'\bstate\s+bank\s+of\s+india\b', caseSensitive: false), 'SBI'),
  (RegExp(r'\bindusind\b', caseSensitive: false), 'IndusInd Bank'),
  (RegExp(r'\bequitas\b', caseSensitive: false), 'Equitas Bank'),
  (RegExp(r'\byes\s+bank\b', caseSensitive: false), 'Yes Bank'),
  (RegExp(r'\bbank\s+of\s+baroda\b', caseSensitive: false), 'BOB'),
  (RegExp(r'\bpunjab\s+national\b', caseSensitive: false), 'PNB'),
  (RegExp(r'\bind\s*money\b|\bindmoney\b', caseSensitive: false), 'Ind Money'),
  (RegExp(r'\bicici\b', caseSensitive: false), 'ICICI Bank'),
  (RegExp(r'\bhdfc\b', caseSensitive: false), 'HDFC Bank'),
  (RegExp(r'\baxis\b', caseSensitive: false), 'Axis Bank'),
  (RegExp(r'\bkotak\b', caseSensitive: false), 'Kotak Bank'),
  (RegExp(r'\bslice\b', caseSensitive: false), 'SLICE'),
  (RegExp(r'\brbl\b', caseSensitive: false), 'RBL Bank'),
  (RegExp(r'\bsbi\b', caseSensitive: false), 'SBI'),
  (RegExp(r'\bamex\b|\bamerican\s+express\b', caseSensitive: false), 'Amex'),
  (RegExp(r'\bhsbc\b', caseSensitive: false), 'HSBC'),
  (RegExp(r'\bbajaj\b', caseSensitive: false), 'Bajaj'),
  (RegExp(r'\bau\s+(?:bank|small\s+finance)\b', caseSensitive: false), 'AU'),
  (RegExp(r'\bfederal\s+bank\b', caseSensitive: false), 'Federal'),
  (RegExp(r'\bcanara\b', caseSensitive: false), 'Canara'),
  (RegExp(r'\bunion\s+bank\b', caseSensitive: false), 'Union'),
  (RegExp(r'\bpsb\b|\bpunjab\s+and\s+sind\b', caseSensitive: false), 'PSB'),
  (RegExp(r'\bbsnl\b', caseSensitive: false), 'BSNL'),
  (RegExp(r'\bairtel\b', caseSensitive: false), 'Airtel'),
  (RegExp(r'\bjio\b', caseSensitive: false), 'Jio'),
  (RegExp(r'\bvodafone\b|\bvi\s+idea\b', caseSensitive: false), 'Vi'),
  (RegExp(r'\bact\s+fibernet\b', caseSensitive: false), 'ACT Fibernet'),
  (RegExp(r'\btata\s+power\b', caseSensitive: false), 'Tata Power'),
  (RegExp(r'\bbescom\b', caseSensitive: false), 'BESCOM'),
  (RegExp(r'\btneb\b|\btangedco\b', caseSensitive: false), 'TANGEDCO'),
  (RegExp(r'\belectricity\b', caseSensitive: false), 'Electricity'),
  (RegExp(r'\bwater\s+(?:bill|board)\b', caseSensitive: false), 'Water'),
  (RegExp(r'\bgas\s+(?:bill|connection)\b|\bindane\b', caseSensitive: false), 'Gas'),
  (RegExp(r'\blic\b', caseSensitive: false), 'LIC'),
];

/// The first known institution named in the message. A relayer's footer
/// ("use the Kotak Bank App") comes after the issuer it is relaying, so the
/// earliest mention is the issuer and the footer is ignored.
String? _knownIssuer(String body) {
  int bestAt = 1 << 30;
  String? best;
  for (final (RegExp re, String name) in _knownIssuers) {
    final RegExpMatch? m = re.firstMatch(body);
    if (m != null && m.start < bestAt) {
      bestAt = m.start;
      best = name;
    }
  }
  return best;
}

/// Extract a due date **near the due phrase**, not the first date in the SMS.
///
/// A BSNL bill prints "Invoice ... dtd 03/06/2026 ... is due by 19/06/2026".
/// Taking the first date made the reminder 16 days early. Anchoring on the
/// phrase that states the due date reads the date the bank actually means, and
/// still handles the reverse word order ("30-Dec-2026 is the last day to pay").
int? _billDueDate(String body, int nowMs) {
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  // "Today is the last day for payment" names its due date relative to the
  // message itself; end of the IST day is the honest deadline.
  if (RegExp(
    r'\b(?:today\s+is\s+(?:the\s+)?last\s+day|last\s+day\s+(?:is\s+)?today|'
    r'due\s+today|pay\s+today)\b',
    caseSensitive: false,
  ).hasMatch(body)) {
    final DateTime ist = istWallClock(nowMs);
    return _istEpoch(ist.year, ist.month, ist.day, 23, 59);
  }
  final List<RegExp> anchors = <RegExp>[
    RegExp(r'due\s+date', caseSensitive: false),
    RegExp(r'due\s+(?:by|on)\b', caseSensitive: false),
    RegExp(r'(?:was|is|are|were)\s+due\b', caseSensitive: false),
    RegExp(r'\bdue\b', caseSensitive: false),
    RegExp(r'\bbefore\b', caseSensitive: false),
    RegExp(r'\blast\s+(?:day|date)\b', caseSensitive: false),
    RegExp(r'\bby\b', caseSensitive: false),
  ];
  for (final RegExp anchor in anchors) {
    for (final RegExpMatch m in anchor.allMatches(body)) {
      final String after = body.substring(
        m.end,
        m.end + 70 > body.length ? body.length : m.end + 70,
      );
      final int? dAfter = parseDate(after, now: now, bias: 'future');
      if (dAfter != null) return dAfter;
      final String before = body.substring(
        m.start - 45 < 0 ? 0 : m.start - 45,
        m.start,
      );
      final int? dBefore = parseDate(before, now: now, bias: 'future');
      if (dBefore != null) return dBefore;
    }
  }
  return parseDate(body, now: now, bias: 'future');
}

final RegExp _billIssuerRe = RegExp(
  r'\b(?:your\s+)?([A-Za-z][A-Za-z&]{2,20}(?:\s+[A-Za-z][A-Za-z&]{2,20})?)\s+'
  r'(?:credit\s+card|card|bill|statement)\b',
  caseSensitive: false,
);

const Set<String> _issuerStop = <String>{
  'the', 'your', 'our', 'total', 'minimum', 'amount', 'credit', 'debit', 'card',
  'bill', 'statement', 'payment', 'due', 'please', 'this', 'that', 'and', 'for',
};

String? _billIssuer(String body) {
  final String? known = _knownIssuer(body);
  if (known != null) return known;
  final RegExpMatch? m = _billIssuerRe.firstMatch(body);
  if (m == null) return null;
  final String name = m.group(1)!;
  // Filter on the lowercased form but keep the original spelling: blanket
  // title-casing turned "SBI" into "Sbi", which is not what the bank calls
  // itself. A word that is entirely lowercase came from running prose ("your
  // electricity bill"), so that one does get capitalised.
  const Set<String> leadingVerbs = <String>{
    'pay', 'paid', 'payment', 'total', 'minimum', 'min', 'remaining', 'your',
    'the', 'this', 'that', 'a', 'an', 'my', 'for', 'of', 'on', 'to', 'from',
  };
  final List<String> words = name
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty && !_issuerStop.contains(w.toLowerCase()))
      .map((String w) => w == w.toLowerCase() ? titleCaseText(w) : w)
      .toList();
  while (words.isNotEmpty && leadingVerbs.contains(words.first.toLowerCase())) {
    words.removeAt(0);
  }
  if (words.isEmpty) return null;
  return words.join(' ');
}

final RegExp _travelCarrierRe = RegExp(
  r'\b(indigo|air\s?india|vistara|spicejet|akasa|redbus|abhibus|makemytrip|'
  r'goibibo|ixigo|cleartrip|yatra|easemytrip|confirmtkt)\b',
  caseSensitive: false,
);

String? _travelCarrier(String body) {
  final RegExpMatch? brand = _travelCarrierRe.firstMatch(body);
  if (brand != null) {
    final String word = brand.group(1)!.toLowerCase();
    if (word == 'air india' || word == 'airindia') return 'Air India';
    return word[0].toUpperCase() + word.substring(1);
  }
  if (RegExp(r'\btrn\s*[:.]|\bir-?cris\b|\brailone\b|\birctc\b', caseSensitive: false)
      .hasMatch(body)) {
    return 'IRCTC';
  }
  // A RailOne / Indian Railways status reply names no IRCTC word, but its
  // "BoardingStn / ReservedUpTo / Current Status" layout is unmistakable.
  if (RegExp(r'\b(?:boarding\s*stn|reserved\s*up\s*to|current\s+status)\b',
          caseSensitive: false)
      .hasMatch(body)) {
    return 'IRCTC';
  }
  final RegExpMatch? m = RegExp(r'\b(train|flight|bus)\b', caseSensitive: false)
      .firstMatch(body);
  if (m == null) return null;
  final String word = m.group(1)!.toLowerCase();
  return word[0].toUpperCase() + word.substring(1);
}

final RegExp _trnRe = RegExp(
  r'\b(?:trn|train)\s*(?:no\.?|number)?\s*[:.]?\s*(\d{1,5})\b',
  caseSensitive: false,
);
final RegExp _classRe = RegExp(
  r'\b(?:cls|class)\s*(?:[:.]|\/)?\s*([A-Z0-9]{1,5})\b',
  caseSensitive: false,
);
final RegExp _irctcSeatRe = RegExp(
  r'\bP\d+\s*[-:]\s*(?:(RAC|RC|W/?L|WL)\s*[,\s]\s*)?([A-Z]{1,3}\d{1,2})\s*[,\s]\s*(\d{1,3})\b',
  caseSensitive: false,
);
final RegExp _coachRe = RegExp(
  r'\b(?:coach|couch|coach\s*\/\s*sd)\s*(?:no\.?)?\s*[:#.-]?\s*([A-Z0-9]{1,4})\b',
  caseSensitive: false,
);
final RegExp _seatRe = RegExp(
  r'\b(?:seat|berth)(?:\s*\/\s*berth)?\s*(?:no\.?|number)?\s*[:#.-]?\s*([A-Za-z0-9\-/]{1,8})\b',
  caseSensitive: false,
);
final RegExp _frmToRe = RegExp(
  r'\b(?:frm|from)\s*[:.]?\s*([A-Za-z][A-Za-z0-9(). ]{0,24}?)\s+to\s*[:.]?\s*([A-Za-z][A-Za-z0-9(). ]{0,24}?)'
  r'(?=[,.;|\n]|\s+(?:on|at|via|dep|dt|doj|class|cls|coach|seat)\b|$)',
  caseSensitive: false,
);
final RegExp _plainRouteRe = RegExp(
  r'\b([A-Z][A-Za-z]+(?:\s+[A-Z][A-Za-z]+)?)\s+to\s+([A-Z][A-Za-z]+(?:\s+[A-Z][A-Za-z]+)?)\b',
);

// Compact IRCTC booking SMS:
//   PNR:5013063932,TRN:16866,DOJ:29-12-26,SL,TJ-MS,DP:21:50,Boarding at TJ only,
//   SRI ARAVINDAN V,S4 1,
//   Fare:345,C Fee:11.8+PG.This rail travel is insured.
//   -IRCTC
// Unlike the chart SMS (`Cls:3A`, `P1-B5,11`), this format has no field labels
// for the class, route or coach/seat: they are bare comma/newline tokens.
final RegExp _compactClassRe = RegExp(
  r'\bDOJ\s*:\s*\d{1,2}[-/]\d{1,2}[-/]\d{2,4}\s*,\s*([A-Z0-9]{1,4})\b',
  caseSensitive: false,
);
final RegExp _compactRouteRe = RegExp(
  r'(?:^|[,\n])\s*([A-Z]{1,5})-([A-Z]{1,5})\s*(?=[,\n]|$)',
);
final RegExp _compactSeatRe = RegExp(
  r'(?:^|[,\n])\s*([A-Z]{1,2}\d{1,3})\s+(\d{1,3})\s*(?=[,\n]|$)',
);

String? _firstGroup(RegExp re, String body) {
  final RegExpMatch? m = re.firstMatch(body);
  return m?.group(1);
}

/// A station code: "NEW DELHI (NDLS)" → NDLS, "tj" → TJ.
String? _stationCode(String raw) {
  String v = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (v.isEmpty) return null;
  final RegExpMatch? paren = RegExp(r'\(([A-Za-z0-9]{1,6})\)').firstMatch(v);
  if (paren != null) return paren.group(1)!.toUpperCase();
  v = v.replaceAll(RegExp(r'[.,;:]+$'), '').trim();
  if (v.isEmpty) return null;
  return v.toUpperCase();
}

/// "Boarding allowed from TJ only", "Boarding Point: SBC", "Board at MAS" → TJ/SBC/MAS.
String? _boardingPoint(String body) {
  final RegExpMatch? m = RegExp(
    r'boarding\s*(?:stn\s*[:.-]?\s*|point\s*[:.-]?\s*|(?:is\s+)?allowed\s+(?:from|at)\s*[:.-]?\s*|(?:from|at)\s*[:.-]?\s*|'
    r'board\s+(?:at|from)\s*[:.-]?\s*)'
    r'([A-Za-z][A-Za-z0-9 .()/&-]{0,30}?)(?=\s+only\b|[.,;\n]|$)',
    caseSensitive: false,
  ).firstMatch(body);
  if (m == null) return null;
  return _stationCode(m.group(1)!);
}

/// One PNR-status / chart-preparation reply parsed as structured fields.
///
/// RailOne / IRCTC status SMS look like:
///   PNR 1013097149 / Train : 16866 UZHAVAN EXPRESS / Journey Dt : 31-12-2026 21:50
///   BoardingStn : TJ / ReservedUpTo : MS / CLASS : SL
///   P1 : Booking Status : GNWL/65/GN ; Current Status : CNF/S5/47/SL
///   ChartStatus : Chart Prepared
class PnrStatus {
  const PnrStatus({
    required this.pnr,
    this.currentStatus,
    this.bookingStatus,
    this.coach,
    this.seat,
    this.trainNo,
    this.travelClass,
    this.fromStation,
    this.toStation,
    this.boardingPoint,
    this.chartStatus,
    this.trainName,
    this.dueAt,
    this.hasStatus = false,
  });

  final String pnr;
  final String? currentStatus;
  final String? bookingStatus;
  final String? coach;
  final String? seat;
  final String? trainNo;
  final String? travelClass;
  final String? fromStation;
  final String? toStation;
  final String? boardingPoint;
  final String? chartStatus;
  final String? trainName;
  final int? dueAt;

  /// True when the SMS actually carries a status line (not just a booking stub).
  final bool hasStatus;
}

final RegExp _currentStatusRe = RegExp(
  r'\bcurrent\s+status\s*[:.\-]?\s*([A-Za-z0-9]+(?:\s*/\s*[A-Za-z0-9]+){0,4})',
  caseSensitive: false,
);
final RegExp _bookingStatusRe = RegExp(
  r'\bbooking\s+status\s*[:.\-]?\s*([A-Za-z0-9]+(?:\s*/\s*[A-Za-z0-9]+){0,4})',
  caseSensitive: false,
);

String? _normalizePnrStatus(String? token) {
  if (token == null || token.trim().isEmpty) return null;
  final List<String> parts = token
      .trim()
      .split('/')
      .map((String s) => s.trim().toUpperCase())
      .where((String s) => s.isNotEmpty)
      .toList();
  if (parts.isEmpty) return null;
  final String first = parts.first;
  if (first == 'CNF' || first == 'CONF' || first == 'CONFIRMED') return 'Confirmed';
  if (first == 'RAC' || first == 'RC') return 'RAC';
  if (RegExp(r'^(?:GNWL|WL|W\/L|RL|RAC|PQWL|TQWL|REGRET|WAITLIST)').hasMatch(first)) {
    final String? digits = parts
        .skip(1)
        .map((String p) => RegExp(r'(\d{1,3})').firstMatch(p)?.group(1))
        .firstWhere((String? d) => d != null, orElse: () => null);
    return digits != null ? 'WL $digits' : 'WL';
  }
  return token.trim();
}

List<String>? _coachSeatFromStatus(String? token) {
  if (token == null) return null;
  final List<String> parts = token
      .trim()
      .split('/')
      .map((String s) => s.trim().toUpperCase())
      .where((String s) => s.isNotEmpty)
      .toList();
  if (parts.length < 3) return null;
  final String coach = parts[1];
  final String seat = parts[2];
  if (!RegExp(r'^[A-Z]{1,2}\d{1,2}$').hasMatch(coach)) return null;
  if (!RegExp(r'^\d{1,3}$').hasMatch(seat)) return null;
  return <String>[coach, seat];
}

PnrStatus? extractPnrStatus(String body, {required int nowMs}) {
  if (body.isEmpty) return null;
  final RegExpMatch? pnrMatch = _pnrRe.firstMatch(body);
  if (pnrMatch == null) return null;
  final String pnr = pnrMatch.group(1)!;
  final String? rawCurrent = _currentStatusRe.firstMatch(body)?.group(1);
  final String? rawBooking = _bookingStatusRe.firstMatch(body)?.group(1);
  final String? current = _normalizePnrStatus(rawCurrent);
  final String? booking = _normalizePnrStatus(rawBooking);
  final List<String>? seatParts = _coachSeatFromStatus(rawCurrent);

  String? trainNo = _firstGroup(_trnRe, body);
  if (trainNo != null && trainNo.length == 1) trainNo = null;
  String? travelClass = _firstGroup(_classRe, body) ??
      _compactClassRe.firstMatch(body)?.group(1);
  String? from;
  String? to;
  final RegExpMatch? route = _frmToRe.firstMatch(body);
  if (route != null) {
    from = route.group(1);
    to = route.group(2);
  } else {
    final RegExpMatch? compact = _compactRouteRe.firstMatch(body);
    if (compact != null) {
      from = compact.group(1);
      to = compact.group(2);
    } else {
      final RegExpMatch? plain = _plainRouteRe.firstMatch(body);
      if (plain != null) {
        from = plain.group(1);
        to = plain.group(2);
      }
    }
  }
  from ??= RegExp(
    r'\b(?:boarding\s*stn|from\s*station|source)\s*[:.=]?\s*([A-Za-z][A-Za-z0-9]{0,5})\b',
    caseSensitive: false,
  ).firstMatch(body)?.group(1);
  to ??= RegExp(
    r'\b(?:reserved\s*up\s*to|to\s*station|destination)\s*[:.=]?\s*([A-Za-z][A-Za-z0-9]{0,5})\b',
    caseSensitive: false,
  ).firstMatch(body)?.group(1);

  final String? chart = _chartStatus(body);
  final bool hasStatus = rawCurrent != null || rawBooking != null || chart != null;
  if (!hasStatus &&
      trainNo == null &&
      travelClass == null &&
      chart == null &&
      from == null &&
      to == null) {
    return null;
  }
  return PnrStatus(
    pnr: pnr.toUpperCase(),
    currentStatus: current,
    bookingStatus: booking,
    coach: seatParts?[0],
    seat: seatParts?[1],
    trainNo: trainNo,
    travelClass: travelClass?.toUpperCase(),
    fromStation: from != null ? _stationCode(from) : null,
    toStation: to != null ? _stationCode(to) : null,
    boardingPoint: _boardingPoint(body),
    chartStatus: chart,
    trainName: _trainName(body),
    dueAt: _travelDue(body, nowMs),
    hasStatus: hasStatus,
  );
}

/// "Chart Prepared" / "Chart Not Prepared", only when the SMS says either.
String? _chartStatus(String body) {
  final RegExpMatch? m = RegExp(r'\bchart\s+(not\s+)?prepared\b', caseSensitive: false)
      .firstMatch(body);
  if (m == null) return null;
  return m.group(1) == null ? 'Chart Prepared' : 'Chart Not Prepared';
}

/// "Train: 12627 KARNATAKA EXP, Journey Date:…" → KARNATAKA EXP. A bare
/// "Train 16866" names no train, so nothing is guessed.
String? _trainName(String body) {
  final List<RegExp> patterns = <RegExp>[
    RegExp(
      r'\btrain\s*[:#-]?\s*\d{2,6}\s+([A-Za-z][A-Za-z0-9 .&\x27-]{2,40}?)'
      r'(?=\s*(?:,|\.|\n|\(|\bfrom\b|\bjourney\b|\bcoach\b|\bclass\b|\bdate\b|$))',
      caseSensitive: false,
    ),
    RegExp(
      r'\btrain\s+name\s*[:#-]?\s*([A-Za-z][A-Za-z0-9 .&\x27-]{2,40}?)'
      r'(?=\s*(?:,|\.|\n|\(|\bfrom\b|\bjourney\b|\bcoach\b|\bclass\b|\bdate\b|$))',
      caseSensitive: false,
    ),
  ];
  for (final RegExp re in patterns) {
    final RegExpMatch? m = re.firstMatch(body);
    if (m != null) {
      final String name = m.group(1)!.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (name.length >= 2) return name.toUpperCase();
    }
  }
  return null;
}

/// A berth word printed beside the seat: "Seat 23 (Lower)" → Lower.
String? _berthType(String body) {
  final RegExpMatch? m = RegExp(
    r'\b(?:seat|berth)[^.\n]{0,40}?[\(\-]\s*(side\s+lower|side\s+upper|lower|middle|upper|window|aisle)\b',
    caseSensitive: false,
  ).firstMatch(body);
  if (m == null) return null;
  return m
      .group(1)!
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .map((String w) => w[0].toUpperCase() + w.substring(1))
      .join(' ');
}

/// Confirmed / RAC / WL n / Waitlist n, only from what the SMS actually says.
String? _ticketStatus(String body, {required bool rac, String? waitlistNo}) {
  if (waitlistNo != null && waitlistNo.isNotEmpty) return 'WL $waitlistNo';
  final RegExpMatch? wl = RegExp(
    r'\b(?:waitlist(?:ed)?|waiting\s+list)\s*(?:no\.?)?\s*[:#-]?\s*(\d{1,3})\b',
    caseSensitive: false,
  ).firstMatch(body);
  if (wl != null) return 'WL ${wl.group(1)}';
  if (rac || RegExp(r'\bRAC\b').hasMatch(body)) return 'RAC';
  if (RegExp(r'(?<!not\s)\bconfirmed\b', caseSensitive: false).hasMatch(body) ||
      RegExp(r'\bCNF\b').hasMatch(body)) {
    return 'Confirmed';
  }
  return null;
}

/// Departure instant for a travel message, in IST. The IRCTC chart SMS has its
/// own fixed layout (`Dt:04-12-26 Dep.Time-13:00 Hrs.`), so read that directly
/// before falling back to a date near "journey"/"departs".
int? _travelDue(String body, int nowMs) {
  final RegExpMatch? ir = RegExp(
    r'\bDt\s*[:.]?\s*(\d{1,2})-(\d{1,2})-(\d{2,4})\b[^\n]{0,60}?\bDep\.?Time\s*[-:]?\s*(\d{1,2}):(\d{2})',
    caseSensitive: false,
  ).firstMatch(body);
  if (ir != null) {
    final int day = int.parse(ir.group(1)!);
    final int month = int.parse(ir.group(2)!);
    final String ys = ir.group(3)!;
    final int year = ys.length == 2 ? 2000 + int.parse(ys) : int.parse(ys);
    final int hh = int.parse(ir.group(4)!);
    final int mm = int.parse(ir.group(5)!);
    if (_validDate(year, month, day) && hh < 24 && mm < 60) {
      return _istEpoch(year, month, day, hh, mm);
    }
  }
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true);
  final List<RegExp> anchors = <RegExp>[
    RegExp(r'journey\s+(?:date|dt)', caseSensitive: false),
    RegExp(r'date\s+of\s+journey', caseSensitive: false),
    RegExp(r'departs?', caseSensitive: false),
    RegExp(r'departure', caseSensitive: false),
    RegExp(r'travel\s+date', caseSensitive: false),
  ];
  for (final RegExp anchor in anchors) {
    for (final RegExpMatch m in anchor.allMatches(body)) {
      final String after = body.substring(
        m.end,
        m.end + 70 > body.length ? body.length : m.end + 70,
      );
      final int? d = parseDate(after, now: now, bias: 'future');
      if (d != null) return d;
    }
  }
  return parseDate(body, now: now, bias: 'future');
}

/// Bill / travel / appointment reminder, only when there is a real obligation.
///
/// Every branch is gated on evidence that the message describes something the
/// user will still need to act on:
///
///  * a **bill** needs an obligation phrase, a due date near that phrase, and
///    either a money amount or a word that names a bill. Promotional "bill
///    due soon" nudges, refunds and ads are not bills.
///  * a **ticket** needs a carrier *and* a journey departure date, and is not a
///    cancellation, refund, insurance, parcel or spend alert.
///  * anything whose due date is already a month behind the message is dropped:
///    a reminder for a bill that was due last month is not a reminder, it is a
///    stack of permanently overdue noise.
Reminder? extractReminder(String body, {required int nowMs, String category = 'personal'}) {
  body = normalizeSmsBody(body);
  if (body.isEmpty) return null;

  const int staleAfterMs = 30 * 24 * 60 * 60 * 1000;

  if (_billWords.hasMatch(body) && !_refundBillRe.hasMatch(body) && !_promoBillRe.hasMatch(body)) {
    final int? due = _billDueDate(body, nowMs);
    final double? amount = _firstMoney(body);
    final bool namesABill = _billNounRe.hasMatch(body);
    if (due != null && due >= nowMs - staleAfterMs && (amount != null || namesABill)) {
      final String? issuer = _billIssuer(body);
      final String headline = issuer != null ? '$issuer payment' : 'Bill payment';
      final String title = amount != null ? '$headline — ₹${_commas(amount)}' : headline;
      return Reminder(
        kind: 'bill',
        title: title.length > 120 ? title.substring(0, 120) : title,
        dueAt: due,
        amount: amount,
        notes: body.length > 200 ? body.substring(0, 200) : body,
        issuer: issuer,
      );
    }
  }

  final bool travelSignal = _carrierWords.hasMatch(body) ||
      RegExp(r'\btrn\s*[:.]', caseSensitive: false).hasMatch(body) ||
      RegExp(r'\b(?:boarding\s*stn|reserved\s*up\s*to|current\s+status|chart\s*status)\b',
              caseSensitive: false)
          .hasMatch(body);
  if (travelSignal && !_travelNoiseRe.hasMatch(body)) {
    final RegExpMatch? pnr = _pnrRe.firstMatch(body);
    final int? due = _travelDue(body, nowMs);
    if (due != null && due >= nowMs - staleAfterMs) {
      final PnrStatus? ps = extractPnrStatus(body, nowMs: nowMs);
      final String? carrier = _travelCarrier(body);
      final List<String> bits = <String>[carrier ?? 'Travel'];
      if (pnr != null) {
        bits.add('PNR ${pnr.group(1)}');
      } else {
        final RegExpMatch? code = _flightCodeRe.firstMatch(body);
        if (code != null) bits.add(code.group(1)!.replaceAll(' ', ''));
      }
      final String title = bits.join(' · ');
      String? trainNo = ps?.trainNo ?? _firstGroup(_trnRe, body);
      if (trainNo != null && trainNo.length == 1) trainNo = null;
      String? travelClass = ps?.travelClass ?? _firstGroup(_classRe, body);
      final RegExpMatch? route = _frmToRe.firstMatch(body);
      String? from = route?.group(1) ?? ps?.fromStation;
      String? to = route?.group(2) ?? ps?.toStation;
      if (route == null) {
        final RegExpMatch? compact = _compactRouteRe.firstMatch(body);
        if (compact != null) {
          from = compact.group(1);
          to = compact.group(2);
        } else {
          final RegExpMatch? plain = _plainRouteRe.firstMatch(body);
          if (plain != null) {
            from = plain.group(1);
            to = plain.group(2);
          }
        }
      }
      // `DOJ:29-12-26,SL,` carries the class as a bare token.
      travelClass ??= _compactClassRe.firstMatch(body)?.group(1);
      String? coach = ps?.coach ?? _firstGroup(_coachRe, body);
      String? seat = ps?.seat ?? _firstGroup(_seatRe, body);
      bool rac = false;
      final List<RegExpMatch> irSeats = _irctcSeatRe.allMatches(body).toList();
      if (irSeats.isNotEmpty) {
        final Set<String> coaches = <String>{};
        final List<String> seats = <String>[];
        for (final RegExpMatch sm in irSeats) {
          final String? status = sm.group(1)?.toUpperCase();
          if (status != null && (status == 'RAC' || status == 'RC')) rac = true;
          coaches.add(sm.group(2)!.toUpperCase());
          seats.add(sm.group(3)!);
        }
        coach ??= coaches.join(', ');
        seat ??= seats.join(', ');
      } else if (coach == null && seat == null) {
        // Compact format: passenger name followed by `S4 1` (coach, seat).
        final List<RegExpMatch> compactSeats =
            _compactSeatRe.allMatches(body).toList();
        if (compactSeats.isNotEmpty) {
          final Set<String> coaches = <String>{};
          final List<String> seats = <String>[];
          for (final RegExpMatch sm in compactSeats) {
            coaches.add(sm.group(1)!.toUpperCase());
            seats.add(sm.group(2)!);
          }
          coach = coaches.join(', ');
          seat = seats.join(', ');
        }
      }
      final String? waitlistNo = RegExp(
        r'\bP\d+\s*[-:]\s*(?:W/?L|WL)\s*[,\s]\s*(\d{1,3})\b',
        caseSensitive: false,
      ).firstMatch(body)?.group(1);
      if (waitlistNo != null) rac = false;
      coach = coach?.toUpperCase();
      final String? ref = pnr?.group(1)?.toUpperCase();
      final String? parsedStatus = ps?.currentStatus ??
          _ticketStatus(body, rac: rac, waitlistNo: waitlistNo);
      final String? bookingStatus = ps?.bookingStatus ??
          ((parsedStatus != null &&
                  (parsedStatus == 'RAC' || parsedStatus.startsWith('WL ')))
              ? parsedStatus
              : null);
      return Reminder(
        kind: 'travel',
        title: title.length > 120 ? title.substring(0, 120) : title,
        dueAt: due,
        amount: _firstMoney(body),
        notes: body.length > 200 ? body.substring(0, 200) : body,
        pnr: pnr?.group(1),
        issuer: ref != null
            ? 'pnr:$ref'
            : (trainNo != null ? 'train:$trainNo' : null),
        coach: coach,
        seat: seat,
        trainNo: trainNo,
        travelClass: travelClass?.toUpperCase(),
        fromStation: _stationCode(from ?? ''),
        toStation: _stationCode(to ?? ''),
        boardingPoint: ps?.boardingPoint ?? _boardingPoint(body),
        chartStatus: ps?.chartStatus ?? _chartStatus(body),
        berth: _berthType(body),
        trainName: ps?.trainName ?? _trainName(body),
        ticketStatus: parsedStatus,
        bookingStatus: bookingStatus,
        statusCheckedAt: ps?.hasStatus == true ? nowMs : null,
      );
    }
  }

  if (_apptWords.hasMatch(body)) {
    final int? due = _reminderDue(body, nowMs);
    if (due != null && due >= nowMs - staleAfterMs) {
      final String first = _firstSentence(body);
      return Reminder(
        kind: 'appointment',
        title: first.isEmpty ? 'Appointment' : (first.length > 120 ? first.substring(0, 120) : first),
        dueAt: due,
        amount: null,
        notes: body.length > 200 ? body.substring(0, 200) : body,
      );
    }
  }

  return null;
}

/// A flight or train number, used to tell two otherwise identical reminders
/// apart ("Indigo" twice is not useful; "Indigo · 6E-2143" is).
final RegExp _flightCodeRe = RegExp(r'\b(\d[A-Z]\s?-?\s?\d{3,4})\b');

/// The first rupee amount in the message, if any.
///
/// BSNL's own bill alerts omit the currency sign: "Your bill of 470.80/- for
/// A/c ...". The anchored "bill of/for" wording is strong enough to read the
/// bare number safely, so the reminder keeps its amount instead of showing a
/// BSNL payment with no figure.
double? _firstMoney(String body) {
  final double? withSign = firstRupeeAmount(body);
  if (withSign != null) return withSign;
  final RegExpMatch? m = RegExp(
    r'\bbill\s+(?:of|for)\s+([0-9]{1,3}(?:,[0-9]{2,3})*(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?)(?:\s*/-)?(?![0-9])',
    caseSensitive: false,
  ).firstMatch(body);
  if (m == null) return null;
  final double? value = double.tryParse(m.group(1)!.replaceAll(',', ''));
  return value == null ? null : (value * 100).roundToDouble() / 100;
}

/// A due date from a date, or from "in 3 days" / "within 2 hrs".
int? _reminderDue(String body, int nowMs) {
  final int? parsed = parseDate(
    body,
    now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
  );
  if (parsed != null) return parsed;
  final RegExpMatch? rel = _relativeDueRe.firstMatch(body);
  if (rel == null) return null;
  final int n = int.parse(rel.group(1)!);
  final bool days = rel.group(2)!.toLowerCase().startsWith('d');
  return nowMs + n * (days ? 86400000 : 3600000);
}

String _firstSentence(String body) {
  final String trimmed = body.trim();
  final int dot = trimmed.indexOf('.');
  final int nl = trimmed.indexOf('\n');
  int cut = -1;
  if (dot >= 0) cut = dot;
  if (nl >= 0 && (cut < 0 || nl < cut)) cut = nl;
  return cut < 0 ? trimmed : trimmed.substring(0, cut);
}

// ---------------------------------------------------------------------------
// deliveries
// ---------------------------------------------------------------------------

const List<List<String>> _couriers = <List<String>>[
  <String>['Blue Dart', r'blue\s?dart|\bbd\b'],
  <String>['Delhivery', r'delhivery'],
  <String>['DTDC', r'dtdc'],
  <String>['Ekart', r'ekart'],
  <String>['XpressBees', r'xpress\s?bees'],
  <String>['Shadowfax', r'shadowfax'],
  <String>['India Post', r'india\s?post|speed\s?post'],
  <String>['FedEx', r'fed\s?ex'],
  <String>['DHL', r'\bdhl\b'],
  <String>['Aramex', r'aramex'],
  <String>['Ecom Express', r'ecom\s?express'],
];

const List<List<String>> _statusPatterns = <List<String>>[
  <String>[
    'delivered',
    r'\b(?:is\s+)?delivered\b|\bdelivered\s+(?:to|at)\b|\bhas\s+been\s+delivered\b|'
        r'\bdelivery\s+attempt\b[^.\n]{0,60}\bsuccessful\b'
  ],
  <String>['out_for_delivery', r'\bout\s+for\s+delivery\b|\barriving\s+today\b|\bwill\s+be\s+delivered\s+today\b'],
  <String>[
    'attempted',
    r'\bdelivery\s+failed\b|\bdelivery\s+attempt\b|\battempted\s+delivery\b|'
        r'\bnot\s+available\s+at\s+the\s+address\b'
  ],
  <String>['rto', r'\brto\b|\breturn(?:ing)?\s+to\s+(?:origin|seller|shipper)\b'],
  <String>['picked_up', r'\bpicked\s+up\b|\bcollected\s+from\b'],
  <String>[
    'in_transit',
    r'\bin\s+transit\b|\bdispatched\b|\bshipped\b|\bhas\s+left\b|\breached\b|'
        r'\bat\s+(?:the\s+)?(?:hub|facility|sorting)\b'
  ],
  <String>['ordered', r'\border\s+(?:placed|confirmed)\b|\bconfirmed\s+your\s+order\b|\bpacked\b'],
];

final RegExp _trackingRe = RegExp(
  r'\b(?:awb|tracking|consignment|docket|shipment|order)\s*(?:no\.?|id|number|#)?\s*[:#]?\s*'
  r'([A-Z0-9][A-Z0-9\-]{7,22})\b',
  caseSensitive: false,
);
final RegExp _trackingBareRe = RegExp(
  r'\b(?:FMPC|FMPP|AWB|DLV)[A-Z0-9]{6,16}\b|\b[A-Z]{2}\d{9}[A-Z]{2}\b',
);
final RegExp _inlandParcelNoRe = RegExp(
  r'\bNo\s*[:.]?\s*([A-Z]{2}\d{9}[A-Z]{2})\b',
  caseSensitive: false,
);

/// The courier and status tables, compiled once.
///
/// These used to be built inside the detection loops, so every message compiled
/// eleven courier patterns and seven status patterns — eighteen regex
/// compilations per message, on a path that runs for every SMS in a sweep.
final List<(String, RegExp)> _courierPatterns = <(String, RegExp)>[
  for (final List<String> entry in _couriers) (entry[0], RegExp(entry[1], caseSensitive: false)),
];
final List<(String, RegExp)> _statusMatchers = <(String, RegExp)>[
  for (final List<String> entry in _statusPatterns) (entry[0], RegExp(entry[1], caseSensitive: false)),
];
final RegExp _deliveryFromRe = RegExp(r"\b(?:from|for|of)\s+([A-Z][A-Za-z0-9&.'\-]{2,20})");
final RegExp _shopRe = RegExp(
  r'\b(amazon|flipkart|myntra|ajio|meesho|nykaa|snapdeal|tatacliq|croma|'
  r'reliance|ikea|decathlon|swiggy|zomato|blinkit|zepto|bigbasket)\b',
  caseSensitive: false,
);
final RegExp _moneyBeforeCodeRe = RegExp(r'(?:₹|rs\.?|inr)\s*$', caseSensitive: false);
final RegExp _decimalAfterCodeRe = RegExp(r'^[.,]\d{2}\b');
final RegExp _accountBeforeCodeRe = RegExp(r'(?:a/c|acc(?:ount)?|card|xx|\*)\s*$', caseSensitive: false);
final RegExp _relativeDueRe = RegExp(
  r'\b(?:in|within)\s+(\d{1,2})\s*(days?|hrs?|hours?)\b',
  caseSensitive: false,
);

/// Courier, tracking id, status and ETA when the SMS is about a parcel.
Delivery? extractDelivery(String body, {required int nowMs}) {
  if (body.isEmpty) return null;

  String? courier;
  for (final (String name, RegExp pattern) in _courierPatterns) {
    if (pattern.hasMatch(body)) {
      courier = name;
      break;
    }
  }

  String? status;
  for (final (String name, RegExp pattern) in _statusMatchers) {
    if (pattern.hasMatch(body)) {
      status = name;
      break;
    }
  }

  String? tracking;
  final RegExpMatch? m = _trackingRe.firstMatch(body);
  if (m != null) {
    final String candidate = trimChars(m.group(1)!.trim(), '-');
    if (!RegExp(r'^\d{1,6}$').hasMatch(candidate)) tracking = candidate;
  }
  if (tracking == null) {
    final RegExpMatch? bare = _trackingBareRe.firstMatch(body);
    if (bare != null) tracking = bare.group(0);
  }
  if (tracking == null) {
    final RegExpMatch? sp = _inlandParcelNoRe.firstMatch(body);
    if (sp != null) tracking = sp.group(1);
  }

  // A courier-less message may still be a parcel (an aggregator's generic
  // shipment alert), but a food-order delivery code is not a parcel: Swiggy's
  // "PLEASE SHARE THIS CODE ... DELIVERED ORDER ... Swiggy Order 2405..."
  // matched tracking+status and invented a parcel from a food order id.
  if (RegExp(
    r'\b(?:share\s+this\s+code|checking\s+all\s+the\s+items|swiggy\s+order)\b',
    caseSensitive: false,
  ).hasMatch(body)) {
    return null;
  }
  if (courier == null && !(tracking != null && status != null)) return null;
  if (status == null && tracking == null) return null;

  final int? eta = status != 'delivered' ? parseDate(body) : null;
  return Delivery(
    courier: courier,
    trackingId: tracking,
    status: status ?? 'in_transit',
    eta: eta,
    merchant: _deliveryMerchant(body),
    itemName: _deliveryItemName(body),
    codAmount: _deliveryCod(body),
    agentPhone: _deliveryAgentPhone(body),
    trackingUrl: _deliveryTrackingUrl(body),
    orderId: _deliveryOrderId(body),
  );
}

final RegExp _deliveryItemRe = RegExp(
  r'\b(?:item|product|order\s+item)\s*[:\-]\s*([^\n,;.]{2,60}?)'
  r'(?=\s+(?:cod|order|is|will|has|track|delivery|https?://)\b|[.;,\n]|$)',
  caseSensitive: false,
);
final RegExp _deliveryCodRe = RegExp(
  r'\bCOD\b(?:\s*(?:amount|amt))?\s*[:\-=]?\s*(?:₹|rs\.?|inr)?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)',
  caseSensitive: false,
);
final RegExp _deliveryCodBeforeRe = RegExp(
  r'(?:₹|rs\.?|inr)\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)\s*(?:as\s+)?\bCOD\b',
  caseSensitive: false,
);
final RegExp _deliveryAgentRe = RegExp(
  r'\b(?:delivery\s+(?:agent|executive|partner|boy|person)|agent|executive|'
  r'delivery\s+contact|contact\s+(?:delivery\s+)?(?:agent|executive|partner))\b'
  r'[^0-9+]{0,40}(?:\+?91[\s-]?)?([6-9]\d{9}|\d{10,12})\b',
  caseSensitive: false,
);
final RegExp _deliveryAgentAltRe = RegExp(
  r'\b(?:call|contact)\s+(?:the\s+)?(?:delivery\s+)?(?:agent|executive|partner|boy)\s*(?:at|on)?\s*[:\-]?\s*'
  r'(?:\+?91[\s-]?)?([6-9]\d{9})\b',
  caseSensitive: false,
);
final RegExp _deliveryOrderRe = RegExp(
  r'\b(?:order\s*(?:id|no\.?|number|#))\s*[:#]?\s*([A-Z0-9][A-Z0-9\-]{3,30})\b',
  caseSensitive: false,
);

String? _deliveryItemName(String body) {
  final RegExpMatch? m = _deliveryItemRe.firstMatch(body);
  if (m == null) return null;
  final String value = m.group(1)!.trim();
  if (value.length < 2) return null;
  return value;
}

double? _deliveryCod(String body) {
  final RegExpMatch? m = _deliveryCodRe.firstMatch(body) ?? _deliveryCodBeforeRe.firstMatch(body);
  if (m == null) return null;
  return double.tryParse(m.group(1)!.replaceAll(',', ''));
}

String? _deliveryAgentPhone(String body) {
  final RegExpMatch? m = _deliveryAgentRe.firstMatch(body) ?? _deliveryAgentAltRe.firstMatch(body);
  if (m == null) return null;
  final String digits = m.group(1)!.replaceAll(RegExp(r'[^0-9]'), '');
  if (digits.length < 10) return null;
  return digits.length > 10 ? digits.substring(digits.length - 10) : digits;
}

String? _deliveryTrackingUrl(String body) {
  final String low = body.toLowerCase();
  // Only a link that actually looks like a tracking link; a generic promo link
  // in a parcel SMS is not the Track button.
  for (final RegExpMatch m in RegExp(
    r'''(?:https?://|www\.)[^\s<>"']+''',
    caseSensitive: false,
  ).allMatches(body)) {
    String raw = m.group(0) ?? '';
    while (raw.isNotEmpty && '.,;:!?)]}>"\''.contains(raw[raw.length - 1])) {
      raw = raw.substring(0, raw.length - 1);
    }
    final String url = raw.toLowerCase().startsWith('www.') ? 'https://$raw' : raw;
    final String lower = url.toLowerCase();
    if (RegExp(r'track|shipment|consignment|awb|delhivery|bluedart|dtdc|ekart|'
            r'xpressbees|indiapost|speedpost|fedex|dhl|aramex|ecom')
        .hasMatch(lower)) {
      return url;
    }
    if (low.contains('track') && raw.isNotEmpty) {
      return url;
    }
  }
  return null;
}

String? _deliveryOrderId(String body) {
  final RegExpMatch? m = _deliveryOrderRe.firstMatch(body);
  if (m == null) return null;
  final String id = m.group(1)!.trim();
  if (RegExp(r'^\d{1,6}$').hasMatch(id)) return null;
  return id;
}

const Set<String> _shopNames = <String>{
  'amazon', 'flipkart', 'myntra', 'ajio', 'meesho', 'nykaa', 'snapdeal', 'tatacliq', 'croma',
  'reliance', 'ikea', 'decathlon', 'swiggy', 'zomato', 'blinkit', 'zepto', 'bigbasket',
};

String? _deliveryMerchant(String body) {
  final RegExpMatch? m = _deliveryFromRe.firstMatch(body);
  if (m != null) {
    final String name = m.group(1)!;
    if (!<String>{'the', 'your', 'order', 'delivery'}.contains(name.toLowerCase())) {
      return tidyMerchant(name);
    }
  }
  final RegExpMatch? shop = _shopRe.firstMatch(body);
  if (shop != null) {
    final String found = shop.group(1)!.toLowerCase();
    if (_shopNames.contains(found)) return tidyMerchant(found);
  }
  return null;
}

// ---------------------------------------------------------------------------
// models + public entry point
// ---------------------------------------------------------------------------

class CodeEntity {
  const CodeEntity({
    required this.code,
    required this.purpose,
    required this.expiresAt,
    required this.confidence,
  });

  final String code;
  final String purpose;
  final int expiresAt;
  final double confidence;

  bool isExpired(int nowMs) => nowMs > expiresAt;
}

class Reminder {
  const Reminder({
    required this.kind,
    required this.title,
    required this.dueAt,
    this.amount,
    this.notes,
    this.pnr,
    this.issuer,
    this.coach,
    this.seat,
    this.trainNo,
    this.travelClass,
    this.fromStation,
    this.toStation,
    this.boardingPoint,
    this.chartStatus,
    this.berth,
    this.trainName,
    this.ticketStatus,
    this.bookingStatus,
    this.statusCheckedAt,
  });

  final String kind; // bill | travel | appointment | delivery | custom
  final String title;
  final int? dueAt;
  final double? amount;
  final String? notes;
  final String? pnr;

  /// Normalised issuer/identity used for dedupe (bank, utility, or PNR/train).
  final String? issuer;
  final String? coach;
  final String? seat;
  final String? trainNo;
  final String? travelClass;
  final String? fromStation;
  final String? toStation;

  /// Boarding station the ticket names ("Boarding allowed from TJ only").
  final String? boardingPoint;

  /// "Chart Prepared" / "Chart Not Prepared" when the SMS states it.
  final String? chartStatus;

  /// Berth type printed beside a seat: Lower, Middle, Upper, Side Lower…
  final String? berth;

  /// Train name as printed ("KARNATAKA EXP"); the number lives in [trainNo].
  final String? trainName;

  /// Confirmed / RAC / WL 8 / Waitlist 8 — whatever the SMS states.
  final String? ticketStatus;

  /// Original booking status when a PNR-status reply prints both, e.g.
  /// "Booking Status: GNWL/65/GN" → "WL 65".
  final String? bookingStatus;

  /// When the current status was last read from an SMS/reply.
  final int? statusCheckedAt;
}

class Delivery {
  const Delivery({
    required this.status,
    this.courier,
    this.trackingId,
    this.eta,
    this.merchant,
    this.itemName,
    this.codAmount,
    this.agentPhone,
    this.trackingUrl,
    this.orderId,
  });

  final String? courier;
  final String? trackingId;
  final String status;
  final int? eta;
  final String? merchant;

  /// What was ordered, when the SMS names it ("Item: ..." or a short product line).
  final String? itemName;

  /// Cash-on-delivery amount when the courier alert prints one.
  final double? codAmount;

  /// Delivery agent / courier contact number, when printed.
  final String? agentPhone;

  /// A link the courier includes to track this parcel.
  final String? trackingUrl;

  /// Merchant order id, distinct from the courier tracking id when both exist.
  final String? orderId;
}

/// Everything extractable from one message.
class Entities {
  Entities({
    List<CodeEntity>? codes,
    this.transaction,
    this.reminder,
    this.delivery,
  }) : codes = codes ?? <CodeEntity>[];

  final List<CodeEntity> codes;
  final Transaction? transaction;
  final Reminder? reminder;
  final Delivery? delivery;

  bool get isEmpty =>
      codes.isEmpty && transaction == null && reminder == null && delivery == null;
}

/// All entities in one message. Never throws: each family is guarded, so an
/// unexpected failure degrades that family to null and the rest still returns.
///
/// [sender] is required because money is the one entity whose *existence*
/// depends on who sent the message: a rupee figure from a personal number is a
/// person typing, not a movement. The store always knows the address, so there
/// is no honest caller that cannot supply it.
Entities extract(
  String body, {
  String category = 'personal',
  required int nowMs,
  String? sender,
}) {
  final Entities result = Entities();
  body = normalizeSmsBody(body);
  if (body.isEmpty) return result;

  List<CodeEntity> codes = <CodeEntity>[];
  try {
    codes = extractCodes(body, nowMs: nowMs, category: category);
  } catch (_) {
    codes = <CodeEntity>[];
  }

  Transaction? transaction;
  Reminder? reminder;
  Delivery? delivery;

  // The money/delivery/reminder extractors stay gated on the category: a scam's
  // "Rs 25,00,000" is not a transaction in the owner's passbook. Codes are not:
  // a real OTP can arrive from a sender the classifier dislikes, and it is still
  // a code the owner must type. See [extractCodes].
  if (category != 'spam') {
    try {
      transaction = extractTransaction(body, nowMs: nowMs, sender: sender);
    } catch (_) {
      transaction = null;
    }
    try {
      delivery = extractDelivery(body, nowMs: nowMs);
    } catch (_) {
      delivery = null;
    }
    try {
      reminder = extractReminder(body, nowMs: nowMs, category: category);
    } catch (_) {
      reminder = null;
    }
  }

  return Entities(
    codes: codes,
    transaction: transaction,
    reminder: reminder,
    delivery: delivery,
  );
}
