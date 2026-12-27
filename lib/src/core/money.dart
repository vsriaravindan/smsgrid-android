/// Money events from Indian transactional SMS.
///
/// A single "amount plus a verb" is not enough to describe what happened in a
/// bank SMS, and treating it that way produced three separate lies:
///
///  * `Rs.100 spent on ICICI Bank Credit Card XX1234. Avl Lmt: Rs.99,900` was read
///    as a **debit of ₹99,900** — because the real amount sits *before* the verb
///    and the parser took the next number it found, which was the available
///    limit. The limit is not money the user spent.
///  * `ICICI Bank Credit Card XX1234: Rs 1,499 spent at AMAZON` was read as a
///    **credit**, because the words "Credit Card" contain the word "credit" and
///    appeared before the verb.
///  * `Payment of Rs 5,000 received on your Credit Card` was read as a **debit
///    spend**, so paying a card bill inflated the month's spending.
///
/// So this module separates four things the old code conflated:
///
///  * **instrument** — credit card, debit card, bank account, wallet, UPI;
///  * **kind** — spend, income, card payment, wallet top-up, refund, transfer;
///  * **the amount that moved**, found by proximity to the verb on either side;
///  * **the numbers that are not the amount** — available limit, account
///    balance, total amount due — each extracted into its own field.
///
/// The technique that makes the verb search honest is [_mask]: before looking for
/// verbs, every instrument phrase and every non-transaction clause is blanked out
/// with spaces *of the same length*, so indices still line up with the original
/// text. "Credit Card" stops pretending to be the verb "credit".
///
/// **What a body says is only half the evidence.** Prose alone cannot tell a bank
/// from a person typing, so three guards stand over the parse. Each one is here
/// because a real message got through without it:
///
///  * [moneySenderAllows] — who sent it. A message from a personal number is
///    never money: the owner's phone has `sghkkbcrty $300000, -₹1,997,000,000
///    spent from your account` from `+917****6561`, a keyboard smash with a joke
///    rupee figure that became a ₹199.7 crore debit and moved the Money hero by
///    a factor of a thousand.
///  * [isAmbiguousCurrency] — a body with two different currencies is refused
///    rather than guessed at, because the same line carried both `$300000` and
///    `-₹1,997,000,000` and the parser silently picked one.
///  * [kMaxTransactionAmount] — an amount no retail alert can report is dropped,
///    so a parse that survives the first two guards still cannot invent a
///    nine-figure movement.
library;

import 'bank_names.dart';

/// Remove invisible formatting characters and normalise no-break spaces.
///
/// Slice's SMS writes "Rs. 2,\u200C000" with a zero-width non-joiner after the
/// comma (its app bolds the digits). The amount pattern stopped at the comma
/// and recorded ₹2.00 instead of ₹2,000 on 21 messages. These characters carry
/// no meaning in an SMS alert, so they are stripped before any parse.
final RegExp _invisibleCharsRe = RegExp(r'[\u200B-\u200F\u202A-\u202E\u2060\uFEFF]');

String normalizeSmsBody(String body) {
  if (body.isEmpty) return body;
  String out = body.contains('\u00A0') ? body.replaceAll('\u00A0', ' ') : body;
  if (_invisibleCharsRe.hasMatch(out)) out = out.replaceAll(_invisibleCharsRe, '');
  return out;
}

final RegExp _coolingPeriodRe = RegExp(
  r'\bcooling\s+period\b[^.]{0,80}\blimit\b|\blimit\b[^.]{0,80}\bcooling\s+period\b',
  caseSensitive: false,
);

/// A UPI mandate being revoked/unblocked is not a payment, even though the
/// message mentions the scheduled amount and an account.
final RegExp _mandateRevokedRe = RegExp(
  r'\b(?:upi[\s-]*)?mandate\b[^.]{0,100}\b(?:revok\w*|cancel+ed|deleted|expired)\b'
  r'|\bfunds\s+will\s+be\s+unblocked\b',
  caseSensitive: false,
);

/// Money moved between two slice pockets (Store / Emergency fund → savings):
/// an internal transfer, not spending and not new money entering the bank.
final RegExp _sliceInternalRe = RegExp(
  r'\bto\s+slice\b[^.]{0,30}\bsavings\b',
  caseSensitive: false,
);

// ---------------------------------------------------------------------------
// rupee amounts
// ---------------------------------------------------------------------------

const String _moneyPrefix =
    r'(?:₹|(?<![a-z])rs\.?\s*|(?<![a-z])inr\s*|(?<![a-z])rupees\s*)';
// The trailing lookahead is load-bearing. Without it the Indian-grouping
// alternative matches a *prefix*: "Rs 99900" parsed as 999, and "Rs 1200" as 120,
// because the engine happily accepts the first, shorter branch and never
// backtracks to the plain-number branch.
const String _amountPattern =
    r'([0-9]{1,3}(?:,[0-9]{2,3})*(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?)(?![0-9])';

/// `Rs 1,499.00`, `₹499`, `INR 24,500` — the only shape of money this app accepts.
///
/// The rupee prefix is required. Indian bank SMS are full of bare numbers —
/// reference ids, card tails, `call 18001080`, dates like `07-Dec-26` — and a
/// pattern that accepts a bare number will eventually pick one of them.
final RegExp rupeeAmountRe = RegExp(
  '$_moneyPrefix$_amountPattern',
  caseSensitive: false,
);

double? moneyValue(String token) {
  final double? value = double.tryParse(token.replaceAll(',', ''));
  if (value == null) return null;
  return (value * 100).roundToDouble() / 100;
}

/// The first rupee amount in [text], if any.
double? firstRupeeAmount(String text) {
  final RegExpMatch? m = rupeeAmountRe.firstMatch(text);
  if (m == null) return null;
  return moneyValue(m.group(1)!);
}

// ---------------------------------------------------------------------------
// the four quantities
// ---------------------------------------------------------------------------

/// Text that introduces a number which is **not** the transaction amount.
///
/// Masked away before the amount search, and parsed separately afterwards.
// These patterns interpolate `_moneyPrefix` and `_amountPattern`, so they are
// ordinary strings, not raw ones: inside `r'...'` the `$` is literal and the
// pattern would look for the text "$_moneyPrefix" instead of a rupee sign.
//
// `_link` is the bit Indian banks put between a label and its number:
// "Available limit **is** Rs 99900", "Total Amount Due **is now** Rs 2000",
// "Balance **:** Rs 4500". Without it the label matches and the amount does not.
const String _link = r'\s*(?:(?:is|now|of|be|remains)\s+)*[:=]?\s*';

final RegExp _availableLimitRe = RegExp(
  // The word after "available" must be limit/lmt. Allowing an optional
  // `bal(ance)?` here made "Available Balance: Rs 5,400" report both a balance and
  // a credit limit of the same number.
  '(?:available|avl|avail)\\s*(?:credit\\s*)?(?:limit|lmt)\\b$_link'
  '$_clauseAmount',
  caseSensitive: false,
);
final RegExp _creditLimitRe = RegExp(
  'credit\\s*limit\\b$_link$_clauseAmount',
  caseSensitive: false,
);
final RegExp _balanceClauseRe = RegExp(
  '(?:available|avl|avail|closing|current|updated|ledger|remaining|wallet)\\s*'
  '(?:balance|bal)\\b$_link$_clauseAmount',
  caseSensitive: false,
);
final RegExp _shortBalanceRe = RegExp(
  // "Balance: Rs 6,900" and "Bal: Rs 4,500" are the same field; requiring the
  // bare token "bal" missed the spelled-out word.
  '\\bbal(?:ance)?\\b$_link$_clauseAmount',
  caseSensitive: false,
);
final RegExp _dueClauseRe = RegExp(
  '(?:total|minimum|min)\\s*(?:amount|amt)?\\s*due\\b$_link$_clauseAmount',
  caseSensitive: false,
);

/// Amounts that appear *behind a label* may omit the rupee sign.
///
/// "Avl Bal 45,000" and "minimum due 921" are common, and the label is a strong
/// enough anchor to make a bare number safe. The transaction amount itself still
/// requires the sign: without an anchor, "call 18001080" and card tails are just
/// numbers.
const String _clauseAmount = '(?:$_moneyPrefix)?$_amountPattern';

double? _amountOf(RegExpMatch m) => moneyValue(m.group(1)!);

/// Available credit remaining on a card. Never a balance.
double? availableLimitOf(String body) {
  final RegExpMatch? m = _availableLimitRe.firstMatch(body) ?? _creditLimitRe.firstMatch(body);
  if (m == null) return null;
  return _amountOf(m);
}

/// Account or wallet balance after the movement.
double? balanceOf(String body) {
  final RegExpMatch? m = _balanceClauseRe.firstMatch(body) ?? _shortBalanceRe.firstMatch(body);
  if (m == null) return null;
  return _amountOf(m);
}

/// Total amount due on a credit card. Not a balance and not a spend.
double? dueAmountOf(String body) {
  final RegExpMatch? m = _dueClauseRe.firstMatch(body);
  if (m == null) return null;
  return _amountOf(m);
}

// ---------------------------------------------------------------------------
// masking
// ---------------------------------------------------------------------------

/// Phrases replaced by spaces before verb and amount detection.
///
/// Length is preserved so a match found in the masked string indexes the same
/// span in the original. The list is ordered: "credit card" must go before the
/// bare word "card", and both before any clause that mentions a limit.
final List<RegExp> _maskPatterns = <RegExp>[
  // Instrument names, which shadow the verbs.
  RegExp(r'(?:credit|debit)[\s-]*card', caseSensitive: false),
  RegExp(r'amazon\s*pay\s*(?:icici\s*bank\s*)?(?:credit\s*)?card', caseSensitive: false),
  RegExp(r'\b(?:one\s*card|slice\s*card|simpl|cred)\b', caseSensitive: false),
  RegExp(r'\bcard\b', caseSensitive: false),
  // Card tails: "XX1234", "ending 4321", "** 1234".
  RegExp(r'\b(?:xx+|\*{2,}|ending(?:\s*with)?)\s*\d{2,4}\b', caseSensitive: false),
  // Numbers that are not the amount.
  _availableLimitRe,
  _creditLimitRe,
  _dueClauseRe,
  _balanceClauseRe,
  _shortBalanceRe,
  // Statement noise that carries digits.
  RegExp(r'\bcall\s+\d{6,}', caseSensitive: false),
];

String _mask(String body) {
  final List<int> chars = body.codeUnits.toList(growable: false);
  final List<int> out = List<int>.from(chars);
  for (final RegExp pattern in _maskPatterns) {
    for (final RegExpMatch m in pattern.allMatches(body)) {
      for (int i = m.start; i < m.end; i++) {
        out[i] = 0x20;
      }
    }
  }
  return String.fromCharCodes(out);
}

// ---------------------------------------------------------------------------
// verbs
// ---------------------------------------------------------------------------

final RegExp _debitVerbs = RegExp(
  r'\b(?:debited|debit|spent|withdrawn|withdrawal|paid|payment\s+of|purchases?|purchased|'
  r'transferred|transfer\s+of|sent|deducted|charged|used\s+for|dr)\b',
  caseSensitive: false,
);

final RegExp _creditVerbs = RegExp(
  r'\b(?:credited|credit|received|deposited|refund(?:ed)?|reversed|cashback|'
  r'salary|added\s+to|cr)\b',
  caseSensitive: false,
);

// ---------------------------------------------------------------------------
// instruments and kinds
// ---------------------------------------------------------------------------

const List<String> _cardBrands = <String>[
  'slice', 'onecard', 'one card', 'simpl', 'cred', 'fibe', 'uni card',
];

const List<String> _walletBrands = <String>[
  'mobikwik', 'amazon pay', 'paytm', 'freecharge', 'phonepe wallet', 'jiowallet',
];

/// Is this message a movement of money into or out of a BANK account, as
/// opposed to a card-side event?
///
/// Without this, the ledger's "net" cannot be computed. The bank debit that pays
/// a card bill and the card's own confirmation of that payment are stored
/// identically — both `card_payment | credit_card | debit | 6000` — because
/// [instrumentOf] returns `credit_card` on its first test whenever the body says
/// "credit card", and the very commonest Indian bill SMS is
/// `Rs 6,000 debited from A/c XX4321 towards credit card payment`. So neither the
/// instrument nor the kind can tell the two apart, and counting one of them as
/// spending makes a card payment look like a spree while counting neither leaves
/// the money out of "net" entirely.
///
/// The rule, in the order the evidence has to be weighed. The question is always
/// **what did the money move from** — not "does the word 'account' appear".
///
///  * The **card's own** account (`card account`, `credit card account`,
///    `card a/c`) is the card side, and this is checked before anything that looks
///    for an account at all. A refund "credited to your card account XX5005" is
///    money coming back to the card; reading it as bank income turned a refund into
///    a salary-sized credit in `cash_net`.
///  * A **movement verb bound to an account** — `debited from your account`,
///    `debited from A/c XX4321`, `credited to your salary account` — is the holder's
///    bank account, whatever card word appears later in the sentence. The verb
///    matters: `Rs 6,000 debited from your account towards your credit card
///    payment` is a bank debit that names a card, while `Rs 1,899 spent on your
///    Credit Card. Pay now from your account` is a card purchase with an
///    invitation, and only the first one moved money out of the bank.
///  * An ATM, or a cash withdrawal, is money out of an account.
///  * An available/credit limit is quoted only on card-side messages, and it is
///    the only marker on a brand-only card that never says "credit card"
///    (`YES BANK Card XX8820`), so it decides the card side.
///  * A card named in words — "credit card", a co-branded card name, `card XX1234`
///    — is card-side.
///  * A **masked tail** (`XX5005`, `****1234`, `ending 5005`) with no account
///    moved from is a card too: `Rs 1,899 spent on XX8820 at FLIPKART` names no
///    account at all, and the digits are the only evidence there is.
///  * Otherwise the message is treated as bank-side: an unattributable debit is
///    money that may have left the bank, and leaving it out would hide it.
bool isCashFlow(String body) {
  final String low = body.toLowerCase();

  // The CARD's account, not the holder's. First, because every branch below
  // that looks for an account would otherwise claim it — `card account XX5005`
  // has both an account word and a tail, and the tail is a card number.
  if (_cardAccountRe.hasMatch(low)) return false;

  // Money moved out of (or into) an account, named or not. This has to beat the
  // card branches: the standard Indian card-bill debit says "debited from A/c
  // XX4321 towards credit card payment", and no card word may outvote the account
  // the money actually left.
  if (_accountMovementHasHappened(low)) return true;

  // Cash out of an ATM is a bank movement even when the message names the
  // debit card that opened it.
  if (RegExp(r'\batm\b|\bcash\s+withdrawal\b').hasMatch(low)) return true;

  // A card limit is the one thing only a card message carries.
  if (availableLimitOf(body) != null) return false;

  // An account named by its own digits, with no card limit to contradict it. No
  // verb needed here: `A/c XX4321 to A/c XX9988` is a transfer between the
  // holder's own accounts and the money still left one. Placed after the limit
  // check so a card alert that happens to quote an account cannot claim this.
  if (_bankAccountRe.hasMatch(low)) return true;

  // A card named in words — "credit card", a co-branded card name, `card XX1234`
  // — is card-side.
  //
  // A *debit* card is not: the alert names a card, but the money came out of the
  // holder's bank account, and that account is exactly what the message does not
  // print a tail for. Checked before the generic "credit card" test below, which
  // never matched it, and before `_maskedTailRe`, which did — every Kotak debit
  // purchase ("Rs.2009.44 spent via Kotak Debit Card XX7683 at Freecharge Payment
  // Techno … Avl bal Rs.90.20") was classified card-side on the strength of its
  // own card number, so ₹6,028.32 of real account spending reached neither the
  // cash-flow hero nor the passbook. It was invisible twice over: `paymentOf` was
  // reading three of them as repayments of a Kotak credit card (D5), which set
  // `kind = card_payment` and `cash_flow = 0`, so Money counted them as neither
  // cash nor spending.
  if (RegExp(r'\bdebit[\s-]*card\b').hasMatch(low)) return true;

  if (RegExp(r'credit[\s-]*card').hasMatch(low)) return false;
  // Debt branded cards whose name carries no "credit card" words.
  if (RegExp(r'\b(?:slice|one\s*card|onecard|simpl|cred|fibe|uni\s+card)\b').hasMatch(low) &&
      RegExp(r'\bcard\b').hasMatch(low)) {
    return false;
  }
  if (RegExp(r'\bcard\s+(?:account|statement)\b').hasMatch(low)) return false;
  // "Card XX8820", and the bare "spent on XX8820" that never says the word card.
  if (_maskedTailRe.hasMatch(low)) return false;
  return true;
}

/// The card's own account: `card account`, `credit card account`, `card's
/// account`, `card a/c`, `card statement`.
///
/// Deliberately matches the *adjective* `card` immediately before the account
/// word, so "debited from your account towards your credit card payment" is not
/// caught by it — there the card is the destination of the money, not the
/// account it came from.
final RegExp _cardAccountRe = RegExp(
  r"(?:\bcard(?:'s)?|\bone\s*card\b|\bonecard\b|\bslice\b|\bcred\b)"
  r"\s*(?:a/c|ac|acct|account|statement)\b",
  caseSensitive: false,
);

/// A movement verb bound to an account, in one sentence.
///
/// The verb is the whole point. Matching `your account` on its own made a card
/// purchase read as a bank debit whenever the alert added "pay now from your
/// account" — an invitation, not a movement. Requiring a verb, and requiring it
/// inside the same sentence (`[^.]`), keeps the two apart:
///
///   `Rs 6,000 debited from your account towards your credit card payment`  → bank
///   `Rs 1,899 spent on your Credit Card. Pay now from your account.`      → card
///
/// `pay` is deliberately absent from the verb list for exactly that reason.
final RegExp _accountMovementRe = RegExp(
  r'\b(?:debited|credited|withdrawn|withdrawal|deducted|deposited|transferred'
  r'|refunded|received|paid)\b[^.]{0,40}'
  r'\b(?:a/c|acct|account)\b'
  r'|\ba/c\b[^.]{0,40}\b(?:debited|credited)\b',
  caseSensitive: false,
);

/// True when a movement verb is actually reporting money that moved.
///
/// [isCashFlow] asks what money did, so a verb in the future or the conditional is
/// not evidence of anything that happened. Credit-card alerts are written exactly
/// like that — "Rs 94,501 is available on your ICICI Credit Card. Bill **will be
/// debited** from your account on the due date" — and reading the second sentence
/// as a completed debit turned an available-limit reminder into a ₹94,501 bank
/// debit, which then dropped the whole available limit out of `cash_net`. The same
/// shape appears as "as per standing instruction" and "if you do not pay".
///
/// So each match is judged in its own sentence: a sentence carrying a future or
/// conditional marker is skipped, and the message is bank-side only if some other
/// sentence reports a movement in the past or present.
bool _accountMovementHasHappened(String low) {
  for (final RegExpMatch m in _accountMovementRe.allMatches(low)) {
    if (!_isHypothetical(low, m.start, m.end)) return true;
  }
  return false;
}

/// True when the sentence around [start]..[end] of [low] describes something that
/// has not happened yet.
///
/// One sentence either side is enough: "Bill will be debited from your account on
/// the due date" puts the verb and the future marker in the same clause, and every
/// real bank alert that does this keeps them in one sentence. Splitting on `.`, `!`,
/// `?` and newlines matters because the alternative — a fixed character window —
/// let a later "will be" leak backwards into an earlier real debit.
bool _isHypothetical(String low, int start, int end) {
  final int sentenceStart = low.lastIndexOf(RegExp(r'[.!?\n]'), start) + 1;
  final int sentenceEnd = low.indexOf(RegExp(r'[.!?\n]'), end);
  final String sentence =
      low.substring(sentenceStart, sentenceEnd < 0 ? low.length : sentenceEnd);
  return _futureOrConditionalRe.hasMatch(sentence);
}

/// Phrases that make a movement verb hypothetical rather than reported.
///
/// Deliberately narrow. Every entry is a construction that cannot describe money
/// that has already left: "will be debited", "would be charged", "on the due
/// date", "as per standing instruction", "if you". "pay now" is absent on
/// purpose — it is an invitation, and the verb rule already handles it.
final RegExp _futureOrConditionalRe = RegExp(
  r'\b(?:will\s+be|would\s+be|shall\s+be|to\s+be\s+(?:debited|charged|deducted)'
  r'|as\s+per\s+(?:the\s+)?standing\s+instruction|on\s+the\s+due\s+date'
  r'|if\s+you|if\s+not\s+paid|unless\s+paid|auto[\s-]?debit\s+(?:is\s+)?(?:enabled|set))\b',
  caseSensitive: false,
);

/// A masked card number: `XX5005`, `****1234`, `ending with 5005`.
///
/// This is the last resort, and it exists because a card alert does not have to
/// say the word "card": `Rs 1,899 spent on XX8820 at FLIPKART` is unmistakably a
/// card, and the four digits behind a mask are the only evidence in it.
final RegExp _maskedTailRe = RegExp(
  r'(?:xx+|\*{2,}|ending\s*(?:with\s*)?|card\s+no\.?\s*)\s*\d{4}\b',
  caseSensitive: false,
);

/// A bank account named by its own number: `A/c XX3202`, `Acct XX123`,
/// `account XX5678`, `Loan A/C no. 13143062`.
final RegExp _bankAccountRe = RegExp(
  r'\b(?:a/c|ac|acct|account)\s*(?:no\.?|number)?\s*[:#]?\s*'
  r'(?:ending\s*(?:with\s*)?|xx+|\*{2,}|\.{2,})?\s*\d{2,}\b',
  caseSensitive: false,
);

/// Language that asks for money rather than reporting it.
///
/// "kindly ignore if already paid" is the giveaway: the sender cannot know whether
/// it happened, so the message is a request. So is "is the last day to pay".
/// The phrasing that only ever appears when money is being *requested*.
///
/// "to avoid late fee" is deliberately absent: it is bolted onto genuine spend
/// alerts too ("Rs 1,899 spent at FLIPKART ... pay now to avoid late fee"), and
/// treating it as a reminder made a real purchase disappear.
final RegExp _payableNoticeRe = RegExp(
  r'ignore\s+if\s+(?:already\s+)?paid'
  r'|last\s+day\s+to\s+pay'
  r'|to\s+pay\s+your\s+bill'
  r'|pay\s+your\s+bill\s+instantly'
  r'|pay\s+before\s+the\s+due\s+date',
  caseSensitive: false,
);

/// A failed, declined or cancelled movement is not money that moved.
///
/// Some failed-transfer alerts also say the amount has been refunded/credited
/// back; those messages are a real credit entry and are allowed through. A bare
/// "did not go through" or "was declined due to insufficient limit" has no
/// movement to record — and counting one moved the cash-flow hero and card
/// totals by money that never left.
final RegExp _failedMovementRe = RegExp(
  r'\b(?:failed|declined|unsuccessful|did\s+not\s+go\s+through|not\s+processed|'
  r'could\s+not\s+be\s+processed|cancelled|rejected)\b',
  caseSensitive: false,
);
final RegExp _refundCreditedRe = RegExp(
  r'\b(?:has\s+been\s+credited|credited\s+to|credited\s+back|'
  r'refund(?:ed)?\s+(?:back\s+)?to|we\s+have\s+refunded|refund\s+has\s+been\s+(?:credited|processed))\b',
  caseSensitive: false,
);

/// A verb that reports something as done, so the message is not merely a request.
final RegExp _completedMoveRe = RegExp(
  r'\bspent\b|\bpurchased?\b|\bdebited\b|\bwithdrawn\b|\bpaid\s+(?:to|at|via)\b'
  r'|\bpayment\s+of\b.*\b(?:received|successful)\b|\bhas\s+been\s+credited\b',
  caseSensitive: false,
);

/// The lender talking about its own books, which inverts the verb.
final RegExp _lenderVoiceRe = RegExp(
  r'\bwe\s+have\s+received\s+a\s+payment\b',
  caseSensitive: false,
);

/// "repayment ... received", "amount has been credited to your card account".
final RegExp _cardRepaidRe = RegExp(
  r'\brepayment\b.*?\breceived\b|credited\s+to\s+your\s+card\s+account',
  caseSensitive: false,
);

/// A loan account, so an instalment is not a card bill.
final RegExp _loanRe = RegExp(r'\bloan\b', caseSensitive: false);

/// The bare word "card" as a payment instrument.
final RegExp _cardWordRe = RegExp(r'\bcard\b');

/// UPI handles Indian banks actually issue. A bare `@anything` is an email.
final RegExp _upiRe = RegExp(
  r'\bupi\b|@(?:ybl|oksbi|okhdfcbank|okicici|okaxis|apl|ibl|axl|paytm)',
);

/// Which rail the money moved on.
enum Instrument {
  creditCard('credit_card'),
  debitCard('debit_card'),
  account('account'),
  wallet('wallet'),
  upi('upi'),
  unknown('unknown');

  const Instrument(this.wire);
  final String wire;
}

Instrument instrumentOf(String body) {
  final String low = body.toLowerCase();
  final bool saysCreditCard = RegExp(r'credit[\s-]*card').hasMatch(low);
  final bool saysDebitCard = RegExp(r'debit[\s-]*card').hasMatch(low);
  final bool brandCard = _cardBrands.any((String b) => low.contains(b));
  final bool wallet = _walletBrands.any((String b) => low.contains(b));

  if (saysCreditCard) return Instrument.creditCard;
  if (saysDebitCard) return Instrument.debitCard;
  // "Slice Card", "Amazon Pay ICICI Bank Credit Card" arrive without the literal
  // words; the brand plus "card" is enough to know it is a card.
  if (brandCard && low.contains('card')) return Instrument.creditCard;
  // A card's available limit is decisive, and it must beat the wallet check below.
  // "INR 700 spent using ICICI Bank Card ... Avl Limit: INR 1,16,125" was being
  // classified as a *wallet* purely because the shop was named "AMAZON PAY" — the
  // merchant is what was bought, not what paid for it.
  if (availableLimitOf(body) != null && _cardWordRe.hasMatch(low)) {
    return Instrument.creditCard;
  }
  if (wallet) return Instrument.wallet;
  // An account debit that merely *used* UPI is an account movement; only a
  // message with no account reference is a pure UPI transfer.
  if (RegExp(r'\b(?:a/?c|acc(?:ount)?|acct)\b').hasMatch(low)) return Instrument.account;
  if (_upiRe.hasMatch(low)) return Instrument.upi;
  // A bare issuer plus "credit limit" implies a card even without the word.
  if (availableLimitOf(body) != null) return Instrument.creditCard;
  return Instrument.unknown;
}

/// Why the money moved.
///
/// `cardPayment` is its own kind on purpose: paying a card bill must not count as
/// spending, or a month with one ₹50,000 bill payment looks like a spending spree.
enum TxKind {
  spend('spend'),
  income('income'),
  cardPayment('card_payment'),
  refund('refund'),
  transfer('transfer'),
  withdrawal('withdrawal'),
  walletTopup('wallet_topup'),
  /// A loan instalment. Its own kind because it is neither spending nor a card
  /// bill: it pays down a balance the app never sees.
  loanPayment('loan_payment');

  const TxKind(this.wire);
  final String wire;
}

TxKind kindOf({
  required String body,
  required String direction,
  required Instrument instrument,
}) {
  final String low = body.toLowerCase();
  // "Payment of Rs 5,000 received on your Credit Card" is a bill payment, not a
  // purchase: counting it as spend makes one card payment look like a spree.
  // Refunds are checked first. "refund of Rs 799.28 credited to your ICICI Bank
  // Credit Card" is money coming back; matching the credit-card branch first
  // labelled it "paid to card", i.e. exactly backwards.
  final bool refl = RegExp(
    r'\brefund(?:ed)?\b|\breversal\b|\breversed\b|\bcashback\b',
  ).hasMatch(low);
  if (refl) return TxKind.refund;
  if (instrument == Instrument.creditCard &&
      RegExp(r'\bpayment\b').hasMatch(low) &&
      !RegExp(r'\b(?:spent|purchase[sd]?)\b').hasMatch(low)) {
    return TxKind.cardPayment;
  }
  if (direction == 'credit') {
    if (instrument == Instrument.creditCard) return TxKind.cardPayment;
    if (instrument == Instrument.wallet) return TxKind.walletTopup;
    if (RegExp(r'\bsalary\b|\binterest\b|\bdividend\b').hasMatch(low)) return TxKind.income;
    return TxKind.income;
  }
  if (RegExp(r'\batm\b|\bcash\s+withdrawal\b|\bwithdrawn\b').hasMatch(low)) {
    return TxKind.withdrawal;
  }
  if (RegExp(r'\bneft\b|\bimps\b|\brtgs\b').hasMatch(low) &&
      RegExp(r'\btransfer(?:red)?\b').hasMatch(low)) {
    return TxKind.transfer;
  }
  return TxKind.spend;
}

/// The rail name: `upi`, `card`, `wallet`, `netbanking`, `atm`, `auto_debit`.
String? methodOf(String body) {
  final String low = body.toLowerCase();
  if (RegExp(r'\bupi\b|@(?:ybl|oksbi|okhdfcbank|okicici|okaxis|apl|paytm)\b').hasMatch(low)) {
    return 'upi';
  }
  if (RegExp(r'\batm\b').hasMatch(low)) return 'atm';
  if (RegExp(r'\bneft\b').hasMatch(low)) return 'neft';
  if (RegExp(r'\bimps\b').hasMatch(low)) return 'imps';
  if (RegExp(r'\bautopay\b|\bauto[-\s]?debit\b|\bsi\b|\bstanding\s+instruction\b').hasMatch(low)) {
    return 'auto_debit';
  }
  if (RegExp(r'\bnet\s?banking\b|\binternet\s?banking\b').hasMatch(low)) return 'netbanking';
  if (RegExp(r'\bcard\b|\bpos\b|\becom\b').hasMatch(low)) return 'card';
  if (_walletBrands.any((String b) => low.contains(b))) return 'wallet';
  return null;
}

// ---------------------------------------------------------------------------
// merchant / counterparty
// ---------------------------------------------------------------------------

/// Brand keyword → spend category. First hit wins, so specific brands come first.
const Map<String, String> merchantCategories = <String, String>{
  // food
  'swiggy': 'food', 'zomato': 'food', 'domino': 'food', 'eatfit': 'food', 'box8': 'food',
  'blinkit': 'food', 'zepto': 'food', 'bigbasket': 'food', 'instamart': 'food', 'dunzo': 'food',
  'starbucks': 'food', 'kfc': 'food', 'mcdonald': 'food', 'burger': 'food', 'pizza': 'food',
  'cafe': 'food', 'restaurant': 'food', 'bakery': 'food', 'haldiram': 'food', 'chai': 'food',
  // shopping
  'amazon': 'shopping', 'flipkart': 'shopping', 'myntra': 'shopping', 'ajio': 'shopping',
  'nykaa': 'shopping', 'meesho': 'shopping', 'snapdeal': 'shopping', 'tatacliq': 'shopping',
  'croma': 'shopping', 'reliance': 'shopping', 'ikea': 'shopping', 'decathlon': 'shopping',
  'lifestyle': 'shopping', 'shoppers stop': 'shopping', 'firstcry': 'shopping',
  // travel
  'uber': 'travel', 'ola': 'travel', 'rapido': 'travel', 'irctc': 'travel', 'indigo': 'travel',
  'air india': 'travel', 'vistara': 'travel', 'spicejet': 'travel', 'akasa': 'travel',
  'redbus': 'travel', 'makemytrip': 'travel', 'goibibo': 'travel', 'cleartrip': 'travel',
  'ixigo': 'travel', 'yatra': 'travel', 'oyo': 'travel',
  // utilities
  'jio': 'utilities', 'airtel': 'utilities', 'vodafone': 'utilities', 'vi ': 'utilities',
  'bsnl': 'utilities', 'bescom': 'utilities', 'electricity': 'utilities', 'gas bill': 'utilities',
  'broadband': 'utilities', 'act fibernet': 'utilities', 'tata power': 'utilities',
  // entertainment
  'netflix': 'entertainment', 'hotstar': 'entertainment', 'spotify': 'entertainment',
  'prime video': 'entertainment', 'sonyliv': 'entertainment', 'zee5': 'entertainment',
  'bookmyshow': 'entertainment', 'pvr': 'entertainment', 'inox': 'entertainment',
  'youtube': 'entertainment', 'google one': 'entertainment',
  // income
  'salary': 'income', 'interest': 'income', 'dividend': 'income', 'refund': 'income',
  // health
  'apollo': 'health', 'pharmeasy': 'health', '1mg': 'health', 'practo': 'health',
  'hospital': 'health', 'pharmacy': 'health', 'cult': 'health', 'netmeds': 'health',
  // education
  'byju': 'education', 'unacademy': 'education', 'coursera': 'education', 'udemy': 'education',
  'school': 'education', 'college': 'education', 'vedantu': 'education',
  // fuel
  'indian oil': 'fuel', 'iocl': 'fuel', 'bpcl': 'fuel', 'hp petrol': 'fuel', 'shell': 'fuel',
  'petrol': 'fuel', 'fuel': 'fuel',
  // finance
  'zerodha': 'transfer', 'groww': 'transfer', 'upstox': 'transfer', 'mutual fund': 'transfer',
  'sip': 'transfer', 'nps': 'transfer', 'ppf': 'transfer',
  'credit card bill': 'transfer', 'card payment': 'transfer',
  // cash
  'atm': 'cash', 'cash withdrawal': 'cash',
};

/// Words that end a merchant name. Without this, `SWIGGY. Available limit` yields a
/// merchant called "SWIGGY. Available".
const Set<String> _merchantStop = <String>{
  'available', 'avl', 'avail', 'limit', 'lmt', 'balance', 'bal', 'total', 'due',
  'amount', 'amt', 'min', 'minimum', 'is', 'now', 'by', 'for', 'from', 'to', 'at',
  'on', 'via', 'your', 'the', 'a', 'an', 'this', 'that', 'and', 'with', 'has',
  'have', 'been', 'was', 'successfully', 'ending', 'no', 'number',
  'account', 'acct', 'a/c', 'card', 'wallet', 'txn', 'transaction', 'ref', 'upi',
  'bank', 'credit', 'debit', 'please', 'call', 'sms', 'info', 'not', 'you',
};

String titleCaseText(String value) {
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

String trimChars(String s, String chars) {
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
  final String cleaned = name.replaceAll(RegExp(r"[^A-Za-z0-9&'\-.\s]"), ' ');
  final List<String> words = cleaned
      .split(RegExp(r'\s+'))
      .where((String w) => w.isNotEmpty)
      .toList();

  // Cut at the first stop word rather than only trimming the ends: the capture is
  // greedy and routinely runs into the next clause.
  final List<String> kept = <String>[];
  for (final String word in words) {
    final String bare = trimChars(word.toLowerCase(), '.-');
    if (_merchantStop.contains(bare)) break;
    kept.add(word);
    if (kept.length == 3) break;
  }
  if (kept.isEmpty) return null;
  final String joined = trimChars(kept.join(' '), ' .-');
  if (joined.length < 2) return null;
  if (RegExp(r'^[xX*\d]+$').hasMatch(joined)) return null;
  return tidyMerchant(joined);
}

String tidyMerchant(String name) {
  String cleaned = name.replaceAll(RegExp(r'\s+'), ' ').trim();
  // Payment processors prefix the shop: "RAZ*Swiggy", "PAYU*XYZ", "CASHFREE*AB".
  // The separator is sometimes already a space by the time we get here, so only
  // known processor prefixes are stripped — cutting any leading capitalised word
  // would turn "ICICI Bank" into "Bank".
  cleaned = cleaned.replaceFirst(
    RegExp(r'^(?:RAZ|RAZORPAY|PAYU|CASHFREE|BILLDESK|EASEBUZZ|PAYTM|CCAVENUE|OLAM)[\*\s]+',
        caseSensitive: false),
    '',
  );
  cleaned = trimChars(cleaned, ' .,-/');
  if (_isUpper(cleaned) && cleaned.length > 3) return titleCaseText(cleaned);
  if (_isLower(cleaned) && cleaned.length > 2) return titleCaseText(cleaned);
  return cleaned.length > 60 ? cleaned.substring(0, 60) : cleaned;
}

final RegExp _vpaRe =
    RegExp(r'\b([a-z0-9][a-z0-9._\-]{1,30})@([a-z]{2,20})\b', caseSensitive: false);
final RegExp _upiInfoRe = RegExp(
  r'\bUPI\s*/\s*[A-Z0-9]+\s*/\s*[A-Z0-9]+\s*/\s*([A-Za-z0-9 _\-]{2,40})',
  caseSensitive: false,
);
final RegExp _atMerchantRe = RegExp(
  // '.' is deliberately not in the character class: it lets the capture run from
  // "SWIGGY." into the next sentence.
  // '*' is in the class because processors prefix the shop: "on RAZ*Swiggy".
  // Without it the capture stopped at "RAZ" and the real merchant was lost.
  r"\b(?:at|on|to|towards|from)\s+((?:[A-Z][A-Za-z0-9&'\-*]*)(?:\s+[A-Z][A-Za-z0-9&'\-*]*){0,2})",
);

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

String merchantCategory(String? name) {
  if (name == null || name.isEmpty) return 'other';
  final String low = name.toLowerCase();
  for (final MapEntry<String, String> entry in merchantCategories.entries) {
    if (low.contains(entry.key)) return entry.value;
  }
  return 'other';
}

// ---------------------------------------------------------------------------
// accounts
// ---------------------------------------------------------------------------

final RegExp _accountRe = RegExp(
  r'\b(?:a/?c|acc(?:ount)?|acct|card)\s*(?:no\.?|number)?\s*[:#]?\s*'
  r'(?:ending\s*(?:with\s*)?|xx+|\*+|\.\.\.?)*\s*([0-9]{2,4}|[xX*]{2,6}[0-9]{2,4})\b',
  caseSensitive: false,
);
final RegExp _cardEndingRe = RegExp(
  r'\b(?:card|cc)\s*(?:no\.?)?\s*(?:ending\s*(?:with\s*)?|xx+|\*+)\s*([0-9]{4})\b',
  caseSensitive: false,
);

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

final RegExp _txnRefRe = RegExp(
  r'\b(?:txn|ref|rrn|utr|upi)\s*(?:id|no\.?|ref)?\s*[:#]?\s*([A-Z0-9]{8,24})',
  caseSensitive: false,
);

// ---------------------------------------------------------------------------
// who may be a money sender, and how much may move
// ---------------------------------------------------------------------------

/// Headers that only a telecom operator writes: two letters, dash, brand.
final RegExp _dltHeaderRe = RegExp(r'^([A-Za-z]{2})-([A-Za-z0-9._&]+)(?:-([A-Za-z]))?$');

/// Characters a phone number is written with, and nothing that is a brand.
final RegExp _phoneNoiseRe = RegExp(r'[\s()\-.+]');

/// A ten-digit Indian mobile starts 6–9, optionally behind `+91`/`91`/`0`.
final RegExp _mobileRe = RegExp(r'^(?:91|0)?[6-9]\d{9}$');

/// True when [address] is a person's phone rather than a company short code.
///
/// A mobile in any spelling the phone produces, and a number the phone itself
/// masked (`+917****6561`), are both people. Kept here beside the guard that
/// uses it, and deliberately *not* derived from `sender_key.dart`: that file
/// keys conversations, and a change to how a thread is grouped must not be able
/// to quietly turn a person into a bank.
bool isPersonalNumber(String address) {
  final String raw = address.trim();
  if (raw.isEmpty) return false;
  if (_dltHeaderRe.hasMatch(raw)) return false;
  final String digits = raw.replaceAll(_phoneNoiseRe, '');
  if (digits.contains('*')) return digits.replaceAll('*', '').length >= 6;
  // A short code (`57575022`, `9223567840` from a provider) is not a mobile, so
  // the shape decides, not the length: only a real mobile number is a person.
  return _mobileRe.hasMatch(digits);
}

/// The brand of a DLT header, or null for a plain number.
String? _moneyBrand(String address) {
  final RegExpMatch? m = _dltHeaderRe.firstMatch(address.trim());
  return m?.group(2)?.toUpperCase();
}

/// The category letter of a DLT header (`T` transactional, `P` promotional,
/// `S` service), or null for a plain number.
String? _moneyCategoryLetter(String address) {
  final RegExpMatch? m = _dltHeaderRe.firstMatch(address.trim());
  return m?.group(3)?.toUpperCase();
}

/// Markers of a real transactional alert, used only for a sender whose brand we
/// cannot name (a brand-new short code, a wallet's own code).
///
/// The list is deliberately about *structure*, not about verbs or amounts: every
/// marketing SMS in the corpus contains a rupee figure and the word "spent" or
/// "cashback", so prose cannot be the evidence. What a bank alert has and an
/// offer does not is a machine-printed reference: a masked tail, a balance, a
/// limit, an amount due, a UPI handle, or a transaction/reference number.
final List<RegExp> _alertStructure = <RegExp>[
  // A masked tail: XX1234, ** 7064, ending 6621.
  RegExp(r'\b(?:xx+|\*{2,}|ending(?:\s+with)?)\s*(?:xx+|\*+)?\s*\d{2,4}\b',
      caseSensitive: false),
  // An account or card, named and numbered: A/c XX4321, account *3202,
  // A/C# CU3009089177.
  RegExp(r'\b(?:a/c|ac|acct|account|card)\s*(?:no\.?|number)?\s*[:#]?\s*'
      r'(?:ending\s*(?:with\s*)?|xx+|\*{2,}|\.{2,})?\s*[A-Z]{0,3}\d{3,}\b',
      caseSensitive: false),
  // A balance, a limit or an amount due — the fields a marketing SMS never prints.
  RegExp(r'(?:available|avl|avail|closing|current|updated|ledger|remaining|wallet)'
      r'\s*(?:balance|bal)\b', caseSensitive: false),
  RegExp(r'\bbal(?:ance)?\b\s*(?:(?:is|now|of|be|remains)\s+)*[:=]?\s*'
      r'(?:₹|rs\.?\s*|inr\s*)?\d', caseSensitive: false),
  RegExp(r'(?:available|avl|avail)\s*(?:credit\s*)?(?:limit|lmt)\b'
      r'|credit\s*limit\b', caseSensitive: false),
  RegExp(r'(?:total|minimum|min)\s*(?:amount|amt)?\s*due\b', caseSensitive: false),
  // A UPI rail or handle, and a printed transaction reference.
  RegExp(r'\bupi\b|[a-z0-9][a-z0-9._\-]{1,30}@(?:ybl|oksbi|okhdfcbank|okicici|'
      r'okaxis|apl|ibl|axl|paytm)\b', caseSensitive: false),
  RegExp(r'\b(?:txn|ref|rrn|utr|reference)\s*(?:id|no\.?|number|ref)?\s*[:#]?\s*'
      r'[a-z0-9][a-z0-9\-]{4,}\b', caseSensitive: false),
  // A printed receipt for a bill: `Order no. 2-006039184781`, `consumer no.
  // 07103`. A confirmation receipt names the thing it is a receipt for; a
  // marketing SMS has nothing to receipt. Measured: this is what keeps the
  // owner's genuine ₹963 Indane gas payment, which carries no balance, no tail
  // and no transaction id.
  RegExp(r'\b(?:order|consumer)\s*(?:id|no\.?|number)\s*[:#]?\s*[a-z0-9][a-z0-9\-]{3,}',
      caseSensitive: false),
];

/// May a message from [sender] become money at all?
///
/// `extractTransaction` used to take no sender, so it parsed prose and nothing
/// else and *any* message could become a transaction. The owner's phone carried
/// `sghkkbcrty $300000, -₹1,997,000,000 spent from your account` from
/// `+917****6561` — a personal number — and it became a ₹199.7 crore debit, the
/// largest number in the ledger by three orders of magnitude. A keyboard smash
/// from a friend must never move the owner's net worth, so the sender decides
/// before the body is read:
///
///  * **A personal number is never money.** Not a mobile in any spelling, not a
///    masked one. This is the whole point of the guard.
///  * **A `-P` header is never money.** The operator's own category letter says
///    marketing, and the corpus proves it: every `-P` row in the owner's history
///    that parsed as a movement was a cashback offer, a loan advert, a mattress
///    discount or a jeweller's sale — ₹163,006 of phantom money across 70 rows.
///  * **A known brand may be money**, whatever the body says. See
///    `kSenderBank` in `bank_names.dart` — the table is reused, never copied, so
///    a brand added there is trusted here on the same day.
///  * **An unknown sender needs structure**: one of [_alertStructure]. That is
///    what keeps a genuine alert from a brand we have never seen (the owner's
///    BSNL, IRCTC, JioHotstar, Swiggy refund and Apay wallet codes all arrive
///    this way) while dropping a person's typo.
bool moneySenderAllows(String address, String body) {
  final String raw = address.trim();
  if (raw.isEmpty) return false;
  if (isPersonalNumber(raw)) return false;
  if (_moneyCategoryLetter(raw) == 'P') return false;
  final String? brand = _moneyBrand(raw);
  if (brand != null && kSenderBank.containsKey(brand)) return true;
  return _alertStructure.any((RegExp r) => r.hasMatch(body));
}

/// `$`, `€`, `£`, `¥` and the ISO codes a foreign-currency line is written with.
final RegExp _foreignCurrencyRe = RegExp(
  r'[$€£¥]\s?\d|\b(?:USD|EUR|GBP|AED|SGD|JPY|CHF|CAD|AUD|QAR|SAR)\b',
  caseSensitive: false,
);

/// A rupee amount that exists in the body.
final RegExp _rupeeFigureRe = RegExp('$_moneyPrefix$_amountPattern', caseSensitive: false);

/// True when [body] quotes **two** different currencies, in which case the rupee
/// figure cannot be assumed to be the amount that moved.
///
/// The junk line carried both `$300000` and `-₹1,997,000,000`; whichever the
/// parser preferred, the answer was a guess. The line that must **not** be
/// affected is the ordinary foreign-currency card alert, which writes the
/// foreign figure first and the rupee figure after a pipe — `USD 10 | Rs. 927.75
/// spent on your credit card` — and the rupee figure there *is* the amount that
/// moved. So the rule is narrower than "two currencies": a body with a rupee
/// figure and a foreign figure is ambiguous only when they are not separated by
/// the pipe the bank uses to write one against the other.
bool isAmbiguousCurrency(String body) {
  if (!_foreignCurrencyRe.hasMatch(body)) return false;
  if (!_rupeeFigureRe.hasMatch(body)) return false;
  // `USD 10 | Rs. 927.75` — the documented shape of a converted amount. The
  // currency code after the pipe has to be spelled the way banks spell it in
  // upper case (`Rs.`, not `rs.`), because a lower-case "rs" is a currency word
  // inside prose rather than a printed label.
  if (RegExp(r'\|\s*(?:₹|(?:RS|INR|Rs)\.?\s*)').hasMatch(body)) return false;
  return true;
}

/// The largest amount a retail bank, card or wallet alert can report: ₹10 crore.
///
/// The ceiling exists because a parse that survives every other guard can still
/// invent a number, and a number that large poisons the one figure the owner
/// looks at. The evidence for the size, measured over their 3,265-message
/// corpus: the largest genuine movement is ₹1,14,995 (an ICICI card spend), the
/// 99th percentile is ₹39,536, and every single row above ₹1,20,000 is either the
/// junk line or a misread. ₹10 crore is a hundred times the genuine maximum, so
/// no real retail alert is near it, while business and HNI accounts — which this
/// app does not target and whose alerts this app has never seen — are not
/// silently clipped either: they are dropped whole, which is the honest answer
/// for an amount the parser cannot defend.
const double kMaxTransactionAmount = 100000000;

// ---------------------------------------------------------------------------
// the model and the entry point
// ---------------------------------------------------------------------------

/// One money movement, with the things that are *not* the amount kept apart.
class Transaction {
  const Transaction({
    required this.direction,
    required this.kind,
    required this.instrument,
    required this.amount,
    required this.currency,
    required this.category,
    required this.occurredAt,
    this.method,
    this.account,
    this.merchant,
    this.balance,
    this.availableLimit,
    this.dueAmount,
    this.ref,
    this.raw,
    this.cashFlow = true,
  });

  /// `debit` = money left the user, `credit` = money arrived.
  final String direction;

  /// Why it moved: spend, income, cardPayment, refund, transfer, withdrawal,
  /// walletTopup. A card payment is not a spend.
  final String kind;

  /// `credit_card`, `debit_card`, `account`, `wallet`, `upi`, `unknown`.
  final String instrument;

  final double amount;
  final String currency;
  final String? method;
  final String? account;
  final String? merchant;
  final String category;

  /// Account or wallet balance after the movement. Never a card limit.
  final double? balance;

  /// Remaining credit on a card. Never a balance.
  final double? availableLimit;

  /// Total amount due on a card. Never a spend.
  final double? dueAmount;

  /// Whether this message moved money into or out of a **bank account**, as
  /// opposed to reporting a card-side event. See [isCashFlow] for why the
  /// instrument and the kind cannot answer this.
  final bool cashFlow;

  final int occurredAt;
  final String? ref;
  final String? raw;

  bool get isCard => instrument == 'credit_card' || instrument == 'debit_card';
  bool get isSpend => direction == 'debit' && kind == 'spend';
}

/// Parse one money movement out of [body], or null if it is not one.
///
/// [occurredAt] is the timestamp to record; the caller owns date parsing so this
/// module has no dependency on the date code and no cycle with `extract.dart`.
///
/// [sender] is who the message came from, and it is *not* optional in the sense
/// that matters: when it is supplied, [moneySenderAllows] must let that sender
/// become money before a rupee figure in the body is believed. A caller that
/// omits it gets the old body-only behaviour, which is why every production path
/// must pass it — `extract()` forwards the sender from the message record. The
/// default exists so the parser stays unit-testable on a body alone; it is a
/// testing affordance, not a way to run the app.
Transaction? extractTransaction(
  String body, {
  required int nowMs,
  int? occurredAt,
  String? sender,
}) {
  body = normalizeSmsBody(body);
  if (body.isEmpty) return null;

  // Informational notices that use movement words without any money moving.
  // A cooling-period limit explains a newly opened account's first-24-hours
  // cap ("money gets deducted if the UPI PIN is used"), and a revoked UPI
  // mandate says the scheduled amount will be *unblocked*.
  if (_coolingPeriodRe.hasMatch(body) || _mandateRevokedRe.hasMatch(body)) {
    return null;
  }

  // Who said it, before what it says. A body is prose; the sender is identity.
  // Without this a keyboard smash from a friend became a ₹199.7 crore debit.
  if (sender != null && !moneySenderAllows(sender, body)) return null;

  // Two currencies in one line and no pipe joining them: the rupee figure is a
  // guess, so there is no defensible amount to record.
  if (isAmbiguousCurrency(body)) return null;

  // A failed/declined movement with no credited refund is not money that moved.
  if (_failedMovementRe.hasMatch(body) && !_refundCreditedRe.hasMatch(body)) {
    return null;
  }

  // Read the non-amount quantities from the original text, then work on a masked
  // copy so they cannot be mistaken for the amount and instrument names cannot be
  // mistaken for verbs.
  final double? availableLimit = availableLimitOf(body);
  final double? balance = balanceOf(body);
  final double? dueAmount = dueAmountOf(body);
  // A reminder that a bill is payable is not a payment. Without this, "30-Nov-2026
  // is the last day to pay ICICI Credit card bill of Rs. 95818.62 ... Kindly ignore
  // if already paid" was recorded as having *spent* 95,818.62 — a phantom debit for
  // every nudge the bank sent.
  // Both halves matter: a payable phrase with no completed movement is a request,
  // but a payable phrase attached to "spent at FLIPKART" is still a purchase.
  if (_payableNoticeRe.hasMatch(body) && !_completedMoveRe.hasMatch(body)) return null;

  final String masked = _mask(body);

  final RegExpMatch? debit = _debitVerbs.firstMatch(masked);
  final RegExpMatch? credit = _creditVerbs.firstMatch(masked);
  if (debit == null && credit == null) return null;

  // A lender describes its own books: "we have received a payment of Rs 5223
  // against your Loan A/C" and "Repayment of Rs 200 received for the slice credit
  // card" both mean the *customer* paid. Taken at face value, the verb credits
  // the customer's account and the money appears as income.
  final String low = body.toLowerCase();
  final bool lenderVoice = _lenderVoiceRe.hasMatch(masked) ||
      _cardRepaidRe.hasMatch(masked);

  String direction;
  final int verbStart;
  final int verbEnd;
  // A verb in a sentence about the future is not a movement, so there is no
  // transaction to extract. This is the same rule [isCashFlow] applies, and it has
  // to be applied here too: the cash-flow flag alone left the row in place and the
  // Money screen still added its amount, so a card limit alert became a 94,501
  // "spend" whose only wrongness was that it did not count toward one total.
  if (_isHypothetical(low, (debit ?? credit)!.start, (debit ?? credit)!.end)) {
    return null;
  }

  if (debit != null && credit != null) {
    // "Rs 500 debited ... Rs 500 credited" happens on reversals; earliest wins.
    final bool debitFirst = debit.start <= credit.start;
    direction = debitFirst ? 'debit' : 'credit';
    verbStart = debitFirst ? debit.start : credit.start;
    verbEnd = debitFirst ? debit.end : credit.end;
  } else {
    direction = debit != null ? 'debit' : 'credit';
    verbStart = (debit ?? credit)!.start;
    verbEnd = (debit ?? credit)!.end;
  }

  if (lenderVoice) direction = 'debit';
  final bool sliceInternal = _sliceInternalRe.hasMatch(body) &&
      RegExp(r'\b(?:transferred|withdrawal)\b', caseSensitive: false)
          .hasMatch(body);
  // "You transferred Rs. 2,000 from Store to slice xx1547 savings" is money
  // arriving in the savings account, not leaving it.
  if (sliceInternal) direction = 'credit';

  // The masked body has the limit/balance/due clauses blanked, so every rupee
  // amount left in it is a genuine candidate.
  double? amount = _nearestAmount(masked, verbStart, verbEnd);
  if (amount == null || amount <= 0) return null;

  // An amount above [kMaxTransactionAmount] is not a retail movement, so the
  // parse is wrong somewhere and the row is dropped whole. Keeping it and hoping
  // the UI hides it is not an option: the hero sums every row it is given.
  if (amount > kMaxTransactionAmount) return null;

  // The masked copy already had the limit, balance and due clauses blanked, so
  // an amount left in it is a genuine candidate even when it happens to equal
  // the closing balance: BPCL wrote "purchase of Rs.1000 ... Closing Balance
  // Rs.1000", and swapping the amount out turned a ₹1,000 fuel purchase into
  // the ₹108.12 per-litre rate. Do not second-guess the masked parse.

  final Instrument instrument = instrumentOf(body);
  TxKind kind = kindOf(body: body, direction: direction, instrument: instrument);
  if (lenderVoice) {
    kind = _loanRe.hasMatch(low) && !_cardWordRe.hasMatch(low)
        ? TxKind.loanPayment
        : TxKind.cardPayment;
  }
  if (sliceInternal) kind = TxKind.transfer;
  final String? merchant = _extractMerchant(body);

  String category = merchantCategory(merchant);
  if (sliceInternal) {
    category = 'transfer';
  } else {
    if (kind == TxKind.cardPayment) category = 'transfer';
    if (category == 'other') {
      if (kind == TxKind.income || kind == TxKind.walletTopup || kind == TxKind.refund) {
        category = 'income';
      } else if (kind == TxKind.withdrawal) {
        category = 'cash';
      } else if (instrument != Instrument.creditCard &&
          instrument != Instrument.debitCard &&
          RegExp(r'\bneft\b|\bimps\b|\brtgs\b|\bupi\b', caseSensitive: false).hasMatch(body)) {
        // A UPI rail on a card purchase ("spent on credit card ... UPI Ref")
        // does not turn a shop purchase into a transfer. Only an account/wallet
        // movement with no known merchant falls back to transfer.
        category = 'transfer';
      }
    }
  }

  final int occurred = occurredAt ?? nowMs;

  return Transaction(
    direction: direction,
    kind: kind.wire,
    instrument: instrument.wire,
    amount: amount,
    currency: 'INR',
    method: methodOf(body),
    account: _extractAccount(body),
    merchant: merchant,
    category: category,
    balance: balance,
    availableLimit: availableLimit,
    dueAmount: dueAmount,
    occurredAt: occurred,
    ref: _txnRefRe.firstMatch(body)?.group(1),
    raw: body.length > 500 ? body.substring(0, 500) : body,
    cashFlow: sliceInternal ? false : isCashFlow(body),
  );
}

/// The rupee amount closest to the verb, on either side.
///
/// Choosing only amounts *after* the verb is what turned `Rs 100 spent on ICICI
/// Bank Credit Card. Avl Lmt: Rs 99,900` into a ₹99,900 debit: the real amount
/// was before the verb, so the parser took the next number it could find.
double? _nearestAmount(String masked, int verbStart, int verbEnd) {
  double? best;
  int bestDistance = 1 << 30;
  for (final RegExpMatch m in rupeeAmountRe.allMatches(masked)) {
    final double? value = moneyValue(m.group(1)!);
    if (value == null) continue;
    final int distance =
        m.end <= verbStart ? verbStart - m.end : (m.start >= verbEnd ? m.start - verbEnd : 0);
    if (distance < bestDistance) {
      best = value;
      bestDistance = distance;
    }
  }
  return best;
}
