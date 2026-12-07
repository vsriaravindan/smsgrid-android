/// Entity extraction from Indian transactional SMS.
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

// ---------------------------------------------------------------------------
// shared regex helpers
// ---------------------------------------------------------------------------

const String _moneyPrefix = r'(?:₹|(?<![a-z])rs\.?\s*|(?<![a-z])inr\s*|(?<![a-z])rupees\s*)';
const String _amt = r'([0-9]{1,3}(?:,[0-9]{2,3})*(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?)';

final RegExp _moneyRe = RegExp('$_moneyPrefix$_amt', caseSensitive: false);
final RegExp _balanceRe = RegExp(
  r'(?:avl|avail(?:able)?|closing|updated|current)\s*(?:\.)?\s*(?:bal(?:ance)?)[^0-9₹]{0,24}'
  '(?:$_moneyPrefix)?$_amt',
  caseSensitive: false,
);
final RegExp _balanceShortRe = RegExp(
  r'\bbal(?:ance)?\s*[:=]?\s*(?:' + _moneyPrefix + r')?' + _amt,
  caseSensitive: false,
);

final RegExp _debitWords = RegExp(
  r'\b(debited|debit|withdrawn|withdrawal|spent|paid|payment of|purchase[sd]?|'
  r'transferred|transfer of|sent|deducted|charged|dr\b)',
  caseSensitive: false,
);
final RegExp _creditWords = RegExp(
  r'\b(credited|credit|received|deposited|refund(?:ed)?|reversed|cashback|'
  r'salary|cr\b|added to)',
  caseSensitive: false,
);

final RegExp _accountRe = RegExp(
  r'\b(?:a/?c|acc(?:ount)?|card|cc)\s*(?:no\.?|number)?\s*[:#]?\s*'
  r'(?:ending\s*(?:with\s*)?|xx+|\*+|\.\.\.?)*\s*([0-9]{2,4}|[xX*]{2,6}[0-9]{2,4})\b',
  caseSensitive: false,
);
final RegExp _cardEndingRe = RegExp(
  r'\b(?:card|cc)\s*(?:no\.?)?\s*(?:ending\s*(?:with\s*)?|xx+|\*+)\s*([0-9]{4})\b',
  caseSensitive: false,
);

final RegExp _vpaRe = RegExp(r'\b([a-z0-9][a-z0-9._\-]{1,30})@([a-z]{2,20})\b', caseSensitive: false);
final RegExp _upiInfoRe = RegExp(
  r'\bUPI\s*/\s*[A-Z0-9]+\s*/\s*[A-Z0-9]+\s*/\s*([A-Za-z0-9 _\-]{2,40})',
  caseSensitive: false,
);
final RegExp _atMerchantRe = RegExp(
  r"\b(?:at|to|towards|from)\s+((?:[A-Z][A-Za-z0-9&.'\-]*)(?:\s+[A-Z][A-Za-z0-9&.'\-]*){0,3})",
);
final RegExp _txnRefRe = RegExp(
  r'\b(?:txn|ref|rrn|utr|upi)\s*(?:id|no\.?|ref)?\s*[:#]?\s*([A-Z0-9]{8,24})',
  caseSensitive: false,
);
final RegExp _pnrRe = RegExp(
  r'\b(?:pnr|pnp)\s*(?:no\.?|number|:)?\s*([0-9]{8,12}|[A-Z]{2,3}[0-9]{6,8})\b',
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

/// Python's `_mk` — midnight-relative UTC epoch ms, or null for an invalid date.
int? _mk(int y, int mo, int d, [int hh = 9, int mm = 0]) {
  if (!_validDate(y, mo, d)) return null;
  if (hh < 0 || hh > 23 || mm < 0 || mm > 59) return null;
  return DateTime.utc(y, mo, d, hh, mm).millisecondsSinceEpoch;
}

int _resolveYear(int month, int day, DateTime now, String bias) {
  int year = now.year;
  if (!_validDate(year, month, day)) return year;
  final DateTime candidate = DateTime.utc(year, month, day);
  final DateTime today = DateTime.utc(now.year, now.month, now.day);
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
  final DateTime ref = now ?? DateTime.now().toUtc();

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
  r'code)\b',
  caseSensitive: false,
);
final RegExp _codeRe = RegExp(r'(?<!\d)([0-9]{4,8})(?!\d)');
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

/// OTP-ish codes with purpose and expiry. Scam messages are skipped entirely.
List<CodeEntity> extractCodes(String body, {required int nowMs, String? category}) {
  if (body.isEmpty || category == 'spam') return <CodeEntity>[];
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
// transactions
// ---------------------------------------------------------------------------

/// Merchant keyword → spend category. Insertion order matters: first hit wins.
const Map<String, String> _merchantCategories = <String, String>{
  'swiggy': 'food', 'zomato': 'food', 'dominos': 'food', 'domino': 'food', 'eatfit': 'food',
  'box8': 'food', 'blinkit': 'food', 'zepto': 'food', 'bigbasket': 'food', 'instamart': 'food',
  'starbucks': 'food', 'kfc': 'food', 'mcdonald': 'food', 'cafe': 'food', 'restaurant': 'food',
  'amazon': 'shopping', 'flipkart': 'shopping', 'myntra': 'shopping', 'ajio': 'shopping',
  'nykaa': 'shopping', 'meesho': 'shopping', 'snapdeal': 'shopping', 'tatacliq': 'shopping',
  'croma': 'shopping', 'reliance': 'shopping', 'ikea': 'shopping', 'decathlon': 'shopping',
  'uber': 'travel', 'ola': 'travel', 'rapido': 'travel', 'irctc': 'travel', 'indigo': 'travel',
  'airindia': 'travel', 'vistara': 'travel', 'spicejet': 'travel', 'redbus': 'travel',
  'makemytrip': 'travel', 'goibibo': 'travel', 'cleartrip': 'travel', 'akasa': 'travel',
  'jio': 'utilities', 'airtel': 'utilities', 'vodafone': 'utilities', 'vi ': 'utilities',
  'bsnl': 'utilities', 'bescom': 'utilities', 'electricity': 'utilities', 'gas': 'utilities',
  'water bill': 'utilities', 'broadband': 'utilities', 'act fibernet': 'utilities',
  'netflix': 'entertainment', 'hotstar': 'entertainment', 'spotify': 'entertainment',
  'prime video': 'entertainment', 'sonyliv': 'entertainment', 'zee5': 'entertainment',
  'bookmyshow': 'entertainment', 'pvr': 'entertainment', 'inox': 'entertainment',
  'salary': 'income', 'interest': 'income', 'dividend': 'income', 'refund': 'income',
  'apollo': 'health', 'pharmeasy': 'health', '1mg': 'health', 'practo': 'health',
  'hospital': 'health', 'pharmacy': 'health', 'cult': 'health',
  'byju': 'education', 'unacademy': 'education', 'coursera': 'education', 'udemy': 'education',
  'school': 'education', 'college': 'education',
  'hp': 'fuel', 'indian oil': 'fuel', 'iocl': 'fuel', 'bpcl': 'fuel', 'shell': 'fuel',
  'petrol': 'fuel', 'fuel': 'fuel',
  'zerodha': 'transfer', 'groww': 'transfer', 'upstox': 'transfer', 'mutual fund': 'transfer',
  'sip': 'transfer', 'nps': 'transfer', 'ppf': 'transfer',
  'atm': 'cash', 'cash withdrawal': 'cash',
};

double? _moneyValue(String token) {
  final double? value = double.tryParse(token.replaceAll(',', ''));
  if (value == null) return null;
  return (value * 100).roundToDouble() / 100;
}

/// Categorise a merchant name by keyword. Public so the UI can reuse it.
String merchantCategory(String? name) {
  if (name == null || name.isEmpty) return 'other';
  final String low = name.toLowerCase();
  for (final MapEntry<String, String> entry in _merchantCategories.entries) {
    if (low.contains(entry.key)) return entry.value;
  }
  return 'other';
}

List<List<int>> _balanceSpans(String body) {
  final List<List<int>> spans = <List<int>>[];
  for (final RegExpMatch m in _balanceRe.allMatches(body)) {
    spans.add(<int>[m.start, m.end]);
  }
  for (final RegExpMatch m in _balanceShortRe.allMatches(body)) {
    spans.add(<int>[m.start, m.end]);
  }
  return spans;
}

/// Money value closest to the direction verb, ignoring balance clauses.
double? _pickAmount(String body, int verbStart, int verbEnd) {
  final List<List<int>> blocked = _balanceSpans(body);
  final List<List<num>> candidates = <List<num>>[];
  for (final RegExpMatch m in _moneyRe.allMatches(body)) {
    final double? value = _moneyValue(m.group(1)!);
    if (value == null) continue;
    final int start = m.start;
    final int end = m.end;
    bool inside = false;
    for (final List<int> span in blocked) {
      if ((span[0] <= start && start < span[1]) || (span[0] < end && end <= span[1])) {
        inside = true;
        break;
      }
    }
    if (inside) continue;
    candidates.add(<num>[start, value]);
  }
  if (candidates.isEmpty) return null;

  final List<List<num>> after = candidates.where((List<num> c) => c[0] >= verbStart).toList();
  if (after.isNotEmpty) {
    after.sort((List<num> a, List<num> b) => a[0].compareTo(b[0]));
    return after.first[1].toDouble();
  }
  candidates.sort((List<num> a, List<num> b) => a[0].compareTo(b[0]));
  return candidates.last[1].toDouble();
}

String? _extractAccount(String body) {
  final RegExpMatch? card = _cardEndingRe.firstMatch(body);
  if (card != null) return 'XX${card.group(1)}';
  final RegExpMatch? m = _accountRe.firstMatch(body);
  if (m == null) return null;
  final String digits = m.group(1)!.replaceAll(RegExp(r'\D'), '');
  if (digits.length < 2) return null;
  final String tail = digits.length > 4 ? digits.substring(digits.length - 4) : digits;
  return 'XX$tail';
}

const Set<String> _merchantStop = <String>{
  'your', 'the', 'a', 'an', 'this', 'that', 'account', 'a/c', 'ac', 'card', 'on', 'via',
  'for', 'from', 'to', 'at', 'today', 'avl', 'bal', 'balance', 'by', 'using', 'towards',
  'you', 'and', 'with', 'has', 'have', 'been', 'is', 'was', 'successfully', 'now',
  'ending', 'no', 'number', 'no.',
};

String _titleCase(String value) {
  final List<String> parts = value.split(' ');
  final List<String> out = <String>[];
  for (final String part in parts) {
    if (part.isEmpty) {
      out.add(part);
      continue;
    }
    out.add(part[0].toUpperCase() + (part.length > 1 ? part.substring(1).toLowerCase() : ''));
  }
  return out.join(' ');
}

bool _isUpper(String s) => s == s.toUpperCase() && s.toLowerCase() != s;
bool _isLower(String s) => s == s.toLowerCase() && s.toUpperCase() != s;

String _trimChars(String s, String chars) {
  int start = 0;
  int end = s.length;
  while (start < end && chars.contains(s[start])) {
    start++;
  }
  while (end > start && chars.contains(s[end - 1])) {
    end--;
  }
  return s.substring(start, end);
}

/// Trim a merchant candidate down to something a human would recognise.
String? _cleanMerchant(String? name) {
  if (name == null || name.isEmpty) return null;
  String cleaned = name.replaceAll(RegExp(r"[^A-Za-z0-9&.'\-\s]"), ' ');
  List<String> words = cleaned.split(RegExp(r'\s+')).where((String w) => w.isNotEmpty).toList();
  while (words.isNotEmpty &&
      _merchantStop.contains(_trimChars(words.last.toLowerCase(), '.'))) {
    words.removeLast();
  }
  while (words.isNotEmpty &&
      _merchantStop.contains(_trimChars(words.first.toLowerCase(), '.'))) {
    words.removeAt(0);
  }
  if (words.length > 3) words = words.sublist(0, 3);
  if (words.isEmpty) return null;
  final String joined = _trimChars(words.join(' '), ' .-');
  if (joined.length < 2) return null;
  if (RegExp(r'^[xX*\d]+$').hasMatch(joined)) return null;
  return _tidyMerchant(joined);
}

String _tidyMerchant(String name) {
  String cleaned = name.replaceAll(RegExp(r'\s+'), ' ').trim();
  cleaned = _trimChars(cleaned, ' .,-/');
  if (_isUpper(cleaned) && cleaned.length > 3) return _titleCase(cleaned);
  if (_isLower(cleaned) && cleaned.length > 2) return _titleCase(cleaned);
  return cleaned.length > 60 ? cleaned.substring(0, 60) : cleaned;
}

String? _extractMerchant(String body) {
  final RegExpMatch? upiInfo = _upiInfoRe.firstMatch(body);
  if (upiInfo != null) {
    final String? name = _cleanMerchant(upiInfo.group(1));
    if (name != null) return name;
  }
  final RegExpMatch? toVpa = RegExp(
    r'\b(?:to|towards)\s+(?:vpa\s+|upi\s+id\s+)?([a-z0-9][a-z0-9._\-]{1,30})@([a-z]{2,20})\b',
    caseSensitive: false,
  ).firstMatch(body);
  if (toVpa != null) {
    final String? name = _cleanMerchant(toVpa.group(1)!.replaceAll('.', ' ').replaceAll('_', ' '));
    if (name != null) return name;
  }
  final RegExpMatch? vpa = _vpaRe.firstMatch(body);
  if (vpa != null) {
    final String? name = _cleanMerchant(vpa.group(1)!.replaceAll('.', ' ').replaceAll('_', ' '));
    if (name != null) return name;
  }
  for (final RegExpMatch m in _atMerchantRe.allMatches(body)) {
    final String? name = _cleanMerchant(m.group(1));
    if (name != null) return name;
  }
  return null;
}

/// Debit/credit event with amount, account, merchant, balance, category.
Transaction? extractTransaction(String body, {required int nowMs}) {
  if (body.isEmpty) return null;

  final RegExpMatch? debit = _debitWords.firstMatch(body);
  final RegExpMatch? credit = _creditWords.firstMatch(body);
  if (debit == null && credit == null) return null;

  String direction;
  RegExpMatch verb;
  if (debit != null && credit != null) {
    // "Rs 500 debited... Rs 500 credited" happens on reversals; earliest wins.
    direction = debit.start <= credit.start ? 'debit' : 'credit';
    verb = direction == 'debit' ? debit : credit;
  } else {
    direction = debit != null ? 'debit' : 'credit';
    verb = (debit ?? credit)!;
  }

  final double? amount = _pickAmount(body, verb.start, verb.end);
  if (amount == null || amount <= 0) return null;

  double? balance;
  final RegExpMatch? bm = _balanceRe.firstMatch(body) ?? _balanceShortRe.firstMatch(body);
  if (bm != null) balance = _moneyValue(bm.group(1)!);

  final String? merchant = _extractMerchant(body);
  final String? account = _extractAccount(body);
  String category = merchantCategory(merchant);

  if (direction == 'credit' && category == 'other') {
    if (RegExp(r'\b(?:salary|payroll)\b', caseSensitive: false).hasMatch(body)) {
      category = 'income';
    } else if (RegExp(r'\b(?:refund|reversal|cashback)\b', caseSensitive: false).hasMatch(body)) {
      category = 'income';
    } else {
      category = 'transfer';
    }
  }
  if (direction == 'debit' && category == 'other') {
    category = RegExp(r'\b(?:upi|imps|neft|rtgs|transfer)\b', caseSensitive: false).hasMatch(body)
        ? 'transfer'
        : 'other';
  }

  final int occurred = parseDate(body, bias: 'past') ?? nowMs;
  final RegExpMatch? ref = _txnRefRe.firstMatch(body);

  return Transaction(
    direction: direction,
    amount: amount,
    currency: 'INR',
    account: account,
    merchant: merchant,
    category: category,
    balance: balance,
    occurredAt: occurred,
    ref: ref?.group(1),
    raw: body.length > 500 ? body.substring(0, 500) : body,
  );
}

// ---------------------------------------------------------------------------
// reminders
// ---------------------------------------------------------------------------

final RegExp _billWords = RegExp(
  r'\b(?:due(?:\s+on|\s+by|\s+date)?|pay\s+by|last\s+date|payment\s+due|'
  r'bill\s+of|bill\s+amount|minimum\s+due|total\s+due|statement\s+due|recharge\s+due|'
  r'installment\s+due|emi\s+due|premium\s+due)\b',
  caseSensitive: false,
);
/// A ticket reminder needs an actual carrier.
///
/// The trigger used to be `pnr|train|flight|bus|...`, so any chat that mentioned a
/// PNR — "Got the tickets. PNR is 4512879032" — became a travel reminder with a
/// due date invented from an unrelated number in the sentence. Requiring a
/// carrier word is the difference between a booking and a friend texting you.
final RegExp _carrierWords = RegExp(
  r'\b(?:train|flight|bus|boarding|coach|irctc|indigo|vistara|spicejet|akasa|'
  r'redbus|makemytrip|air\s?india|railway|airlines)\b',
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

/// Bill / travel / appointment reminder, only when there is a real obligation.
///
/// Every branch is gated on evidence that the message describes something the
/// user will still need to act on:
///
///  * a **bill** needs a due date *and* either a money amount or a word that
///    names a bill. Without that guard, "your KYC is due for renewal" and
///    "debited towards SIP AUTOPAY" both became pending bills — one is a nudge,
///    the other is a payment that already happened.
///  * a **ticket** needs a carrier *and* a PNR or a date, so a chat that mentions
///    a booking reference is not treated as travel.
///  * anything whose due date is already a month behind the message is dropped:
///    a reminder for a bill that was due last month is not a reminder, it is a
///    stack of permanently overdue noise.
Reminder? extractReminder(String body, {required int nowMs}) {
  if (body.isEmpty) return null;

  const int staleAfterMs = 30 * 24 * 60 * 60 * 1000;

  if (_billWords.hasMatch(body)) {
    final int? due = _reminderDue(body, nowMs);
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
      );
    }
  }

  if (_carrierWords.hasMatch(body)) {
    final RegExpMatch? pnr = _pnrRe.firstMatch(body);
    final int? due = _reminderDue(body, nowMs);
    if (pnr != null || due != null) {
      final String? carrier = _travelCarrier(body);
      final List<String> bits = <String>[carrier ?? 'Travel'];
      if (pnr != null) {
        bits.add('PNR ${pnr.group(1)}');
      } else {
        final RegExpMatch? code = _flightCodeRe.firstMatch(body);
        if (code != null) bits.add(code.group(1)!.replaceAll(' ', ''));
      }
      final String title = bits.join(' · ');
      return Reminder(
        kind: 'travel',
        title: title.length > 120 ? title.substring(0, 120) : title,
        dueAt: due,
        amount: _firstMoney(body),
        notes: body.length > 200 ? body.substring(0, 200) : body,
        pnr: pnr?.group(1),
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

/// A due date from a date, or from "in 3 days" / "within 2 hrs".
int? _reminderDue(String body, int nowMs) {
  final int? parsed = parseDate(body, now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true));
  if (parsed != null) return parsed;
  final RegExpMatch? rel = _relativeDueRe.firstMatch(body);
  if (rel == null) return null;
  final int n = int.parse(rel.group(1)!);
  final bool days = rel.group(2)!.toLowerCase().startsWith('d');
  return nowMs + n * (days ? 86400000 : 3600000);
}

/// The first rupee amount in the message, if any.
double? _firstMoney(String body) {
  final RegExpMatch? m = _moneyRe.firstMatch(body);
  if (m == null) return null;
  return _moneyValue(m.group(1)!);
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

/// A flight or train number, used to tell two otherwise identical reminders
/// apart ("Indigo" twice is not useful; "Indigo · 6E-2143" is).
final RegExp _flightCodeRe = RegExp(r'\b(\d[A-Z]\s?-?\s?\d{3,4})\b');

String? _billIssuer(String body) {
  final RegExpMatch? m = _billIssuerRe.firstMatch(body);
  if (m == null) return null;
  final String name = m.group(1)!;
  // Filter on the lowercased form but keep the original spelling: blanket
  // title-casing turned "SBI" into "Sbi", which is not what the bank calls
  // itself. A word that is entirely lowercase came from running prose ("your
  // electricity bill"), so that one does get capitalised.
  final List<String> words = name
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty && !_issuerStop.contains(w.toLowerCase()))
      .map((String w) => w == w.toLowerCase() ? _titleCase(w) : w)
      .toList();
  if (words.isEmpty) return null;
  return words.join(' ');
}

final RegExp _travelCarrierRe = RegExp(
  r'\b(train|flight|bus|indigo|air india|vistara|spicejet|akasa|irctc|'
  r'redbus|makemytrip)\b',
  caseSensitive: false,
);

String? _travelCarrier(String body) {
  final RegExpMatch? m = _travelCarrierRe.firstMatch(body);
  if (m == null) return null;
  final String word = m.group(1)!.toLowerCase();
  return word[0].toUpperCase() + word.substring(1);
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
  <String>['delivered', r'\b(?:is\s+)?delivered\b|\bdelivered\s+(?:to|at)\b|\bhas\s+been\s+delivered\b'],
  <String>['out_for_delivery', r'\bout\s+for\s+delivery\b|\barriving\s+today\b|\bwill\s+be\s+delivered\s+today\b'],
  <String>['attempted', r'\bdelivery\s+attempt\b|\battempted\s+delivery\b|\bnot\s+available\s+at\s+the\s+address\b'],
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
final RegExp _trackingBareRe = RegExp(r'\b(?:FMPC|FMPP|AWB|DLV)[A-Z0-9]{6,16}\b');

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
    final String candidate = _trimChars(m.group(1)!.trim(), '-');
    if (!RegExp(r'^\d{1,6}$').hasMatch(candidate)) tracking = candidate;
  }
  if (tracking == null) {
    final RegExpMatch? bare = _trackingBareRe.firstMatch(body);
    if (bare != null) tracking = bare.group(0);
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
  );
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
      return _tidyMerchant(name);
    }
  }
  final RegExpMatch? shop = _shopRe.firstMatch(body);
  if (shop != null) {
    final String found = shop.group(1)!.toLowerCase();
    if (_shopNames.contains(found)) return _tidyMerchant(found);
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

class Transaction {
  const Transaction({
    required this.direction,
    required this.amount,
    required this.currency,
    required this.category,
    required this.occurredAt,
    this.account,
    this.merchant,
    this.balance,
    this.ref,
    this.raw,
  });

  final String direction; // debit | credit
  final double amount;
  final String currency;
  final String? account;
  final String? merchant;
  final String category;
  final double? balance;
  final int occurredAt;
  final String? ref;
  final String? raw;
}

class Reminder {
  const Reminder({
    required this.kind,
    required this.title,
    required this.dueAt,
    this.amount,
    this.notes,
    this.pnr,
  });

  final String kind; // bill | travel | appointment | delivery | custom
  final String title;
  final int? dueAt;
  final double? amount;
  final String? notes;
  final String? pnr;
}

class Delivery {
  const Delivery({
    required this.status,
    this.courier,
    this.trackingId,
    this.eta,
    this.merchant,
  });

  final String? courier;
  final String? trackingId;
  final String status;
  final int? eta;
  final String? merchant;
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
Entities extract(String body, {String category = 'personal', required int nowMs}) {
  final Entities result = Entities();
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

  if (category != 'spam') {
    try {
      transaction = extractTransaction(body, nowMs: nowMs);
    } catch (_) {
      transaction = null;
    }
    try {
      delivery = extractDelivery(body, nowMs: nowMs);
    } catch (_) {
      delivery = null;
    }
    try {
      reminder = extractReminder(body, nowMs: nowMs);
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
