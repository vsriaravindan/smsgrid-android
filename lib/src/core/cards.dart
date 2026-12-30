/// Credit-card cycles: who the card is, what it is owed, and what has been paid.
///
/// The hard part is not reading one message, it is not reading the same thing
/// twice. Two habits of Indian card messaging make that the whole problem:
///
///  * A bill is announced by several merchants. "Your ICICI card is due for
///    60,000" arrives from three apps for one bill. That is one debt, not three.
///  * A repayment is announced twice. Your bank says "Rs 500 debited" and the card
///    says "payment of Rs 500 received" — one payment, seen from both ends.
///
/// Both are handled by giving the *event* an identity rather than the message:
/// a bill by (card, cycle), a payment by (card, amount, day).
library;

import 'money.dart';

/// Which card a message is about.
class CardId {
  const CardId({required this.issuer, this.last4, this.label});

  final String issuer;
  final String? last4;
  final String? label;

  String get key => last4 == null || last4!.isEmpty ? '$issuer|$label' : '$issuer|$last4';

  String get display {
    final String who = issuer.toUpperCase();
    final String tail = last4 == null ? '' : ' $last4';
    final String named = label == null ? '' : ' · $label';
    return '$who$tail$named';
  }

  @override
  bool operator ==(Object other) => other is CardId && other.key == key;

  @override
  int get hashCode => key.hashCode;
}

/// The digits right after the word "card" — never an account number.
///
/// "Rs 500 debited from your ICICI Bank A/c XX3202 towards credit card XX5005"
/// contains two tails and only one is the card. Taking the first four digits in
/// the message attributed the payment to the bank account.
final RegExp _cardTailRe = RegExp(
  // Bounded tightly: "card" then at most a few words, and never across "A/c",
  // which introduces an *account* number rather than a card number.
  r'card\s*(?:no\.?|number)?\s*(?:xx|x{2,6})?\s*(\d{4})\b',
  caseSensitive: false,
);

/// Recognise the card. Issuers are the ones this app is actually used with.
CardId? cardOf(String body) {
  final String low = body.toLowerCase();
  final bool cardWord = RegExp(r'\bcard\b').hasMatch(low);

  // The tail must sit near the word "card". Falling back to any XX1234 in the
  // message picked up account numbers, and each wrong tail became its own card —
  // that is how four real cards became fourteen.
  final String? tail = _cardTailRe.firstMatch(body)?.group(1);

  final String? issuer = _issuerOf(low, cardWord: cardWord);
  if (issuer == null) return null;
  // Issuer plus a tail is not enough: "debited from your ICICI Bank A/c XX3202"
  // names an *account*. Only a card word, or a card-branded line, makes it a card.
  if (!cardWord) return null;

  String? label;
  if (issuer == 'icici' && RegExp(r'amazon\s*pay').hasMatch(low)) {
    label = 'Amazon Pay';
  } else if (issuer == 'icici' && RegExp(r'\bcoral\b').hasMatch(low)) {
    label = 'Coral';
  } else if (issuer == 'rbl' && RegExp(r'save\s*max|savemax').hasMatch(low)) {
    label = 'SaveMax';
  }

  return CardId(issuer: issuer, last4: tail, label: label);
}

/// The issuers this app knows, as the words a message says them with.
const Map<String, String> _issuerPatterns = <String, String>{
  'slice': r'\bslice\b',
  'rbl': r'\brbl\b|ratnakar',
  'icici': r'\bicici\b',
  'hdfc': r'\bhdfc\b',
  'axis': r'\baxis\b',
  'sbi': r'\bsbi\b|state bank',
  'kotak': r'\bkotak\b',
  'idfc': r'\bidfc\b',
  'indian_bank': r'\bindian\s*bank\b',
  'amazon_pay': r'\bamazon\s*pay\b',
};

/// Words that put a bank's name in the *delivery* clause rather than as the issuer.
///
/// Kotak delivers the owner's ICICI and IDFC statements, so their bodies end "use
/// the Kotak Bank App", "-Kotak811" or carry a `kotk.in` link. Reading that as the
/// issuer filed an IDFC ₹6,940.16 statement under `kotak|7683` — another bank's debt
/// on a card the owner actually holds, beside `idfc|0798`.
const List<String> _relayerPhrases = <String>[
  'kotak bank app',
  '-kotak811',
  '-kotak',
  'kotk.in',
  'kotak811',
];

/// The issuer the message is *about*, or null.
///
/// Two rules, in order:
///
///  1. **The name before the word "card" wins.** An alert about a card says whose
///     card it is before it says "card": "IDFC FIRST Bank Credit Card", "ICICI
///     Credit card bill ready for credit card 5005". Everything after that word is
///     the how-to-pay clause, and a relayer's name there is not the issuer.
///  2. **Failing that, the first name in the body that is not a relayer.** The old
///     rule was "first name in a fixed preference order", which let `\bkotak\b`
///     beat `\bidfc\b` no matter where either sat — the relayer won by being higher
///     in the list, not by being right.
String? _issuerOf(String low, {required bool cardWord}) {
  if (!cardWord) {
    for (final MapEntry<String, String> e in _issuerPatterns.entries) {
      if (RegExp(e.value).hasMatch(low)) return e.key;
    }
    return null;
  }

  final RegExpMatch? card = RegExp(r'\bcard\b').firstMatch(low);
  if (card != null) {
    final String before = low.substring(0, card.start);
    String? best;
    int bestAt = -1;
    for (final MapEntry<String, String> e in _issuerPatterns.entries) {
      for (final RegExpMatch m in RegExp(e.value).allMatches(before)) {
        if (m.start > bestAt) {
          bestAt = m.start;
          best = e.key;
        }
      }
    }
    if (best != null) {
      // "ICICI Amazon Pay Credit Card" names the co-brand last, but the card is an
      // ICICI one and "Amazon Pay" is its product label. Taking the co-brand as the
      // issuer dropped the label the Cards screen shows.
      if (best == 'amazon_pay' && RegExp(r'\bicici\b').hasMatch(before)) {
        best = 'icici';
      }
      return best;
    }
  }

  // No name before the card word: take the first that is not a delivery mention.
  String withoutRelayers = low;
  for (final String phrase in _relayerPhrases) {
    withoutRelayers = withoutRelayers.replaceAll(phrase, ' ');
  }
  int bestAt = 1 << 30;
  String? best;
  for (final MapEntry<String, String> e in _issuerPatterns.entries) {
    final RegExpMatch? m = RegExp(e.value).firstMatch(withoutRelayers);
    if (m == null) continue;
    if (m.start < bestAt) {
      bestAt = m.start;
      best = e.key;
    }
  }
  if (best != null) return best;

  // Every mention was a relayer's. Then it is the relayer's own message.
  for (final MapEntry<String, String> e in _issuerPatterns.entries) {
    if (RegExp(e.value).hasMatch(low)) return e.key;
  }
  return null;
}

/// Money as merchants write it: "Rs 60k", "1.5L", "Rs 20,000".
///
/// `money.dart` requires the rupee sign and full digits, which is right for a
/// bank's own wording and wrong for a merchant's.
final RegExp _shorthandRe = RegExp(
  r'(?:rs\.?|inr|₹)?\s*([0-9]+(?:\.[0-9]+)?)\s*(k|l|lac|lakh|cr|crore)\b',
  caseSensitive: false,
);

final RegExp _dueAmountRe = RegExp(
  // The k/L branch is listed first: with the plain-digit branch first, "60k"
  // matched as 60 and the suffix was never seen.
  '(?:total\\s*(?:amount\\s*)?due|amount\\s*due|total\\s*due|bill\\s*(?:amount|of)?|due\\s*(?:amount|for|of)?)'
  // Every linking word a bank uses, repeated: "is now", "amount is", "due for".
  // Allowing only one left "is now" unmatched, so the search fell through to the
  // minimum-due figure later in the same sentence.
  r'\s*(?:(?:is|now|of|amount|amt|the)\s+)*[:=]?\s*(?:rs\.?|inr|₹)?\s*'
  // "1.5L" and "60k" are how people and apps write these; the bare 'l' is real.
  r'([0-9]+(?:\.[0-9]+)?\s*(?:k|lac|lakh|cr|crore|l)\b|[0-9][0-9,]*(?:\.[0-9]{1,2})?)',
  caseSensitive: false,
);
final RegExp _minDueRe = RegExp(
  r'(?:minimum|min)\s*(?:amount\s*)?due\s*(?:is|of|:|:)?\s*(?:rs\.?|inr|₹)?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)',
  caseSensitive: false,
);
const List<String> _months = <String>[
  'jan', 'feb', 'mar', 'apr', 'may', 'jun',
  'jul', 'aug', 'sep', 'oct', 'nov', 'dec',
];
final RegExp _dueDateRe = RegExp(
  r'(?:due\s*date|due\s*on|pay\s*by|by)\D{0,12}'
  r'(\d{1,2})\s*[-\s/.]?\s*([A-Za-z]{3,9}|\d{1,2})\s*[-\s/.]?\s*(\d{2,4})?',
  caseSensitive: false,
);
final RegExp _ddmmyyyyRe = RegExp(
  r'\b(\d{1,2})[-/.](\d{1,2})[-/.](\d{2,4})\b',
);

/// Expand "60k" / "1.5L" / "2Cr" into rupees.
double? _expand(String token) {
  final String cleaned = token.trim().toLowerCase().replaceAll(',', '');
  final RegExpMatch? m = RegExp(r'^([0-9]+(?:\.[0-9]+)?)\s*(k|l|lac|lakh|cr|crore)?$')
      .firstMatch(cleaned);
  if (m == null) return null;
  final double? value = double.tryParse(m.group(1)!);
  if (value == null) return null;
  final String? unit = m.group(2);
  return switch (unit) {
    null => value,
    'k' => value * 1000,
    'l' || 'lac' || 'lakh' => value * 100000,
    'cr' || 'crore' => value * 10000000,
    _ => value,
  };
}

/// A bill being announced.
class BillNotice {
  const BillNotice({
    required this.card,
    required this.dueAmount,
    this.minimumDue,
    this.dueAt,
    this.cycleKey,
  });

  final CardId card;
  final double dueAmount;
  final double? minimumDue;
  final int? dueAt;

  /// "2026-12" — one bill per card per cycle is the entire dedupe story.
  final String? cycleKey;
}

int? _parseDate(String day, String monthPart, String? yearPart, {required int nowMs}) {
  final int? dayNum = int.tryParse(day);
  if (dayNum == null || dayNum < 1 || dayNum > 31) return null;

  int? monthIdx;
  final int? asNumber = int.tryParse(monthPart);
  if (asNumber != null) {
    if (asNumber < 1 || asNumber > 12) return null;
    monthIdx = asNumber - 1;
  } else {
    final String key = monthPart.toLowerCase();
    for (int i = 0; i < _months.length; i++) {
      if (key.startsWith(_months[i])) {
        monthIdx = i;
        break;
      }
    }
  }
  if (monthIdx == null) return null;

  int year = DateTime.fromMillisecondsSinceEpoch(nowMs).year;
  if (yearPart != null) {
    final int? y = int.tryParse(yearPart);
    if (y != null) year = y < 100 ? 2000 + y : y;
  }
  return DateTime(year, monthIdx + 1, dayNum, 12).millisecondsSinceEpoch;
}

/// Read a bill announcement, if this message is one.
BillNotice? billOf(String body, {required int nowMs}) {
  final CardId? card = cardOf(body);
  if (card == null) return null;

  final String low = body.toLowerCase();
  // A payment notice mentions the card too; it is not a new bill.
  if (RegExp(r'\bpayment\b.{0,20}\breceived\b|\brepayment\b').hasMatch(low) &&
      !RegExp(r'\bdue\b').hasMatch(low)) {
    return null;
  }

  final RegExpMatch? dueMatch = _dueAmountRe.firstMatch(body);
  if (dueMatch == null) return null;

  double? amount = _expand(dueMatch.group(1)!);
  if (amount == null || amount <= 0) {
    // "due for 60k" is matched by the shorthand pass instead.
    final RegExpMatch? short = _shorthandRe.firstMatch(body);
    if (short != null) amount = _expand('${short.group(1)}${short.group(2)}');
  }
  if (amount == null || amount <= 0) return null;

  // A minimum-due figure is not the bill.
  final double? minimum = _minDueRe.firstMatch(body) == null
      ? null
      : _expand(_minDueRe.firstMatch(body)!.group(1)!);

  int? dueAt;
  final RegExpMatch? dateMatch = _dueDateRe.firstMatch(body);
  if (dateMatch != null) {
    dueAt = _parseDate(dateMatch.group(1)!, dateMatch.group(2)!, dateMatch.group(3),
        nowMs: nowMs);
  }
  if (dueAt == null) {
    final RegExpMatch? numeric = _ddmmyyyyRe.firstMatch(body);
    if (numeric != null) {
      dueAt = _parseDate(numeric.group(1)!, numeric.group(2)!, numeric.group(3),
          nowMs: nowMs);
    }
  }

  final int anchor = dueAt ?? nowMs;
  final String cycle = cycleKeyOf(anchor);

  return BillNotice(card: card, dueAmount: amount, minimumDue: minimum, dueAt: dueAt, cycleKey: cycle);
}

/// What `recordCardPayment` did with a repayment announcement.
///
/// `ingest` writes a `transactions` row for every message before it knows whether
/// the repayment is new, and `cash_net` sums that table — so the caller has to know
/// *why* a payment was not written. Only a movement already counted by another
/// live, cash-moving row may have its own cash zeroed: zeroing on any fold made the
/// answer depend on which of the two SMS arrived first.
enum CardPaymentOutcome {
  /// A new row was inserted; this message's money moves cash.
  recorded,

  /// A row for this exact card, amount and day already exists — the other side of
  /// the same movement, or the same alert re-sent.
  duplicate,

  /// A row for this card and amount exists on an earlier day printing the same
  /// balance, with no credit landing in between: the same movement announced again.
  restated,
}

/// A repayment being announced.
class PaymentNotice {
  const PaymentNotice({
    required this.card,
    required this.amount,
    required this.source,
  });

  final CardId card;
  final double amount;

  /// Which side of the payment this message came from.
  ///
  /// `card` is the card issuer confirming receipt; `bank` is the account reporting
  /// the debit. One payment produces both, and they must fold into one.
  final String source;
}

final RegExp _cardPaidRe = RegExp(
  r'\bpayment\b|\brepayment\b|\bpaid\b',
  caseSensitive: false,
);

/// A repayment announcement that reports a failure rather than money.
///
/// "IDFC FIRST Bank Credit Card bill payment of Rs. 2,000 did not go through.
/// Try again" carries every mark of a repayment — the card, the word "payment",
/// the amount — and its successful twin ("was successful!") differs by three
/// words. Read without this guard, ₹2,000 the owner never paid reduced what they
/// appear to owe, and its `transactions` row (`kind = card_payment`,
/// `cash_flow = 0`) put a payment that never happened into Money's own breakdown.
/// The twin is in the same corpus, so the two are told apart by the sentence, not
/// by the sender or the shape.
final RegExp _failedPaymentRe = RegExp(
  r'did\s+not\s+go\s+through'
  r'|\bnot\s+(?:been\s+)?(?:processed|completed|successful|credited|received)'
  r'|\bunsuccessful\b'
  r'|\bfailed\b'
  r'|\bdeclined\b'
  r'|\bcould\s+not\s+be\s+processed\b'
  r'|\bcouldn.t\s+be\s+processed\b'
  r'|\bcancelled\b|\bcanceled\b',
  caseSensitive: false,
);

/// A *debit* card spend is never a repayment of a credit-card bill.
///
/// The owner's Kotak debit purchases at a merchant called "Freecharge Payment
/// Techno" read as three ₹2,009.44 repayments of a Kotak credit card: the merchant
/// name contains "Payment", and [_cardPaidRe] matches the word anywhere in the
/// body. The same sentence shape at a merchant without "Payment" in its name
/// ("spent via Kotak Debit Card XX7683 at GYFTR") already returned null, so the
/// merchant was the only thing deciding it — and the amount check could not save
/// it because the balance is quoted separately as "Avl bal Rs.90.20".
///
/// A message that says "debit card" and names no credit card is a spend from an
/// account, whatever the shop is called.
final RegExp _debitCardRe = RegExp(
  r'\bdebit[\s-]*card\b|\bdebit\s+card\s+no\b',
  caseSensitive: false,
);
final RegExp _creditCardRe = RegExp(
  r'\bcredit[\s-]*card\b|\bcredit\s+card\s+(?:no|account|statement)\b',
  caseSensitive: false,
);

/// Language that asks for money rather than reporting it.
///
/// The mirror of `money.dart`'s `_payableNoticeRe`, kept here for the repayment
/// path: `paymentOf` runs *before* the money extractor in `ingest`, so it needs
/// to recognise the same "pay, or else" phrasing on its own.
final RegExp _asksForMoneyRe = RegExp(
  r'ignore\s+if\s+(?:already\s+)?paid'
  r'|last\s+day\s+to\s+pay'
  r'|to\s+pay\s+your\s+bill'
  r'|pay\s+your\s+bill\s+instantly'
  r'|pay\s+before\s+the\s+due\s+date',
  caseSensitive: false,
);

/// Read a repayment announcement, or null.
PaymentNotice? paymentOf(String body, {required int nowMs}) {
  // A message that only asks for money is not a repayment, however much it
  // mentions a card and an amount.
  //
  // `paymentOf` required the word "payment"/"paid" and rejected anything with
  // "due", but a bill reminder says "VLDR-2026 is the last day to pay ICICI Credit
  // card bill of Rs. 95,818.62 ... Kindly ignore if already paid" — no "due", a
  // card, an amount, and the word "pay". So every reminder was recorded as a
  // repayment of its own bill, six of them totalling ₹1,43,476.98 on the owner's
  // phone. That is what left 5005's ₹95,818.62 bill looking unpaid: the reminder
  // "paid" it on a phantom card instead. `money.dart` already knows this
  // distinction ([extractTransaction] returns null for the same bodies), and this
  // is the same rule read once more rather than a second opinion about it.
  if (extractTransaction(body, nowMs: nowMs) == null &&
      _asksForMoneyRe.hasMatch(body)) {
    return null;
  }

  final CardId? card = cardOf(body);
  if (card == null) return null;
  final String low = body.toLowerCase();

  // A loan instalment is not a card payment; money.dart owns that distinction.
  if (RegExp(r'\bloan\b').hasMatch(low)) return null;
  if (!_cardPaidRe.hasMatch(low)) return null;

  // D6: a repayment that did not happen is not a repayment. Checked before the
  // amount is read, because the failure notice carries an amount like any other.
  if (_failedPaymentRe.hasMatch(low)) return null;

  // D5: a debit-card spend is spending, never a repayment of a credit-card bill,
  // whatever the merchant is called.
  if (_debitCardRe.hasMatch(low) && !_creditCardRe.hasMatch(low)) return null;

  // "total amount due" is a bill, not a payment, even though it says "amount".
  if (RegExp(r'\bdue\b').hasMatch(low) &&
      !RegExp(r'\breceived\b|\bcredited\b').hasMatch(low)) {
    return null;
  }

  final RegExpMatch? credit = RegExp(
    r'(?:received|credited|repaid)',
    caseSensitive: false,
  ).firstMatch(low);

  // The card issuer confirming it received money, versus a bank reporting a debit.
  final bool fromCard = credit != null &&
      RegExp(r'\bcard\b|card\s*account').hasMatch(low);
  final bool fromBank = RegExp(r'\bdebited\b|\bdr\b|towards|to\s+card').hasMatch(low);

  final String source = fromCard ? 'card' : (fromBank ? 'bank' : 'card');

  final double? limit = availableLimitOf(body);
  final double? balance = balanceOf(body);
  double? amount = firstRupeeAmount(body);
  if (amount == null) return null;
  if ((limit != null && amount == limit) || (balance != null && amount == balance)) {
    return null;
  }
  if (amount <= 0) return null;

  return PaymentNotice(card: card, amount: amount, source: source);
}

/// Limit/outstanding figures a card SMS prints beside the spend or statement.
///
/// `availableLimitOf` in money.dart returns the remaining limit (Avl Limit);
/// this is the card's total limit and the outstanding balance, kept separately
/// so the Cards screen can show utilisation without confusing "₹1,16,000 left"
/// for the card's credit limit.
class CardLimits {
  const CardLimits({required this.card, this.totalLimit, this.outstanding});

  final CardId card;
  final double? totalLimit;
  final double? outstanding;

  bool get isEmpty => totalLimit == null && outstanding == null;
}

final RegExp _numberToken = RegExp(
  r'(?:₹|rs\.?|inr)?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)(?:\s*(k|l|lac|lakh|cr))?',
  caseSensitive: false,
);
final RegExp _limitKeyword = RegExp(r'\b(?:total|credit)\s+limit\b', caseSensitive: false);
final RegExp _outstandingKeyword = RegExp(
  r'\boutstanding(?:\s+(?:amount|amt|balance|bal))?\b',
  caseSensitive: false,
);

double? _amountNear(String body, RegExp keyword, {required Set<String> excludeBefore}) {
  for (final RegExpMatch m in keyword.allMatches(body)) {
    final String before = body
        .substring(m.start >= 22 ? m.start - 22 : 0, m.start)
        .toLowerCase();
    if (excludeBefore.any(before.contains)) continue;
    final String after = body.substring(
      m.end,
      m.end + 32 > body.length ? body.length : m.end + 32,
    );
    final RegExpMatch? num = _numberToken.firstMatch(after);
    if (num == null) continue;
    final double? value = _expand(num.group(1)! + (num.group(2) ?? ''));
    if (value != null && value > 0) return value;
  }
  return null;
}

CardLimits? limitsOf(String body) {
  if (body.isEmpty) return null;
  final CardId? card = cardOf(body);
  if (card == null) return null;
  final double? total = _amountNear(
    body,
    _limitKeyword,
    excludeBefore: const <String>{'avail', 'available', 'avbl'},
  );
  final double? outstanding = _amountNear(
    body,
    _outstandingKeyword,
    excludeBefore: const <String>{'total amount due'},
  );
  if (total == null && outstanding == null) return null;
  return CardLimits(card: card, totalLimit: total, outstanding: outstanding);
}

/// The cycle key ("2026-12") a moment belongs to.
///
/// Bills are keyed by the month their *due date* falls in. A repayment used to be
/// keyed by the month the money left, which is not the same thing as soon as
/// someone pays a December bill on 2 January: the payment landed in 2026-01, the
/// bill stayed in 2026-12, and the card showed the same debt forever. Everything
/// that names a cycle now goes through here.
String cycleKeyOf(int epochMs) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return '${d.year}-${d.month.toString().padLeft(2, '0')}';
}

/// Whether a settled bill should stop being the card's headline figure.
///
/// A card that bills on the 5th gets a new statement every month. Once the last
/// one is paid and its due date is comfortably past, showing that number as "due"
/// is wrong — the card is *between* statements. Ten days matches the grace window
/// the reminder tiers use, so "past due" means the same thing everywhere.
bool billAwaitsNextCycle({
  required String cycleKey,
  int? dueAt,
  required double outstanding,
  required int nowMs,
  int graceMs = 10 * 86400000,
}) {
  if (outstanding > 0.005) return false;
  if (dueAt == null) return cycleKeyOf(nowMs).compareTo(cycleKey) > 0;
  return nowMs > dueAt + graceMs;
}

/// Day bucket, so the two halves of one payment collide and two payments on
/// different days do not.
String dayKey(int epochMs) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

/// Identity of a repayment: same card, same amount, same day is one payment.
String paymentKey(CardId card, double amount, int at) =>
    '${card.key}|${amount.toStringAsFixed(2)}|${dayKey(at)}';

/// Identity of one *message's* repayment row: card, amount, its own instant, and
/// the id of the SMS that reported it.
///
/// This is what `card_payments.dedupe_key` stores now. The day is deliberately
/// absent: two genuine ₹10,000 payments on one bill, same day, are ordinary, and a
/// key of card+amount+day gave them the same value — so the fold accepted both and
/// `UNIQUE(card_id, dedupe_key)` threw, taking the whole `ingestMany` transaction
/// (every message and every OTP in the sweep) down with it. The key's only job now
/// is to identify a row that has already been written; deciding whether two
/// messages describe one movement belongs to `recordCardPayment`, which has the
/// running balance to answer it with.
String paymentKeyOf(int cardId, double amount, int at, int? messageId) =>
    'card$cardId|${amount.toStringAsFixed(2)}|$at|${messageId ?? 0}';
