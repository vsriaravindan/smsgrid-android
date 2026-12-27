/// Which bank a sender is, in words the owner reads.
///
/// An account transaction stores a masked tail and nothing else — `XX1547` — so
/// before this table the Money list could only print the tail: a row of
/// `XX1547`, `XX3202`, `XX5005` with no hint which bank each one was. The owner
/// asked for "last 4 digit with what bank is it", and the bank is reliably
/// derivable from the short code that sent the message, not from the body.
///
/// Two rules make this table trustworthy rather than a guess:
///
///  * **A brand, not a header.** `JM-KOTAKD-S` is the route `JM-`, the brand
///    `KOTAKD`, and the category `-S`. Only the brand is looked up, so a new
///    carrier prefix cannot silently empty the map.
///  * **Two codes, one bank.** `KOTAKB` and `KOTAKD` are two short codes Kotak
///    uses (bank and its second service); both must read "Kotak", and a merge on
///    the code would have shown the owner two banks they do not have.
///
/// `test/bank_names_test.dart` pins every brand in here against a real message
/// from the owner's corpus, and checks the classifier gives each one a
/// transaction vote — the table and `assets/rules.json` cannot drift apart
/// without a test going red.
library;

/// Brand (the DLT header minus the route and the category letter) → the name a
/// person would say. Keys are upper-case; lookup upper-cases what it is given.
///
/// Deliberately *not* exhaustive over Indian banking. An unknown brand returns
/// null and the UI falls back to the bare tail, which is honest: inventing
/// "Bank" for a code we do not know turns an unknown into a wrong answer.
const Map<String, String> kSenderBank = <String, String>{
  // The owner's own accounts, measured from their corpus.
  'SLCBNK': 'slice',
  'INDBNK': 'Indian Bank',
  'EQUTAS': 'Equitas',
  'KOTAKB': 'Kotak',
  'KOTAKD': 'Kotak',
  'ICICIT': 'ICICI',
  'ICICIO': 'ICICI',
  'ICICIS': 'ICICI',
  'RBLBNK': 'RBL',
  'RBLCRD': 'RBL',
  'SBMIND': 'SBM Bank',
  'CIBILA': 'CIBIL',
  'CRDSAI': 'CRED',
  'HDFCBK': 'HDFC',
  'HDFCBANK': 'HDFC',
  'YESBNK': 'Yes Bank',
  'IDFCFB': 'IDFC First',
  'AXISBK': 'Axis',
  'SBIN': 'SBI',
  'SBIINB': 'SBI',
  'AMEXIN': 'Amex',
  'PAYTMB': 'Paytm',
  'JUPITR': 'Jupiter',
  'FIBNK': 'Fi',
  'AUBANK': 'AU',
  'FEDBNK': 'Federal',
  'BOBSMS': 'BOB',
  'CANBNK': 'Canara',
  'PNBSMS': 'PNB',
  'UNIONB': 'Union',
};

/// The bank that sent a message from [address], or null when the brand is not
/// one we can name.
///
/// A personal number returns null: a human is not a bank, and a masked number's
/// digits are not a brand.
String? bankForSender(String address) {
  final String brand = _brand(address);
  if (brand.isEmpty) return null;
  return kSenderBank[brand.toUpperCase()];
}

/// The brand part of a sender: route and category letter removed.
///
/// Kept here as well as in `sender_key.dart` so this file stands alone in a test
/// without pulling in the whole keying story; the two agree, and
/// `bank_names_test.dart` checks it against real headers.
String _brand(String address) {
  final String raw = address.trim();
  final RegExpMatch? dlt =
      RegExp(r'^([A-Za-z]{2})-([A-Za-z0-9._&]+)(?:-([A-Za-z]))?$').firstMatch(raw);
  if (dlt != null) return dlt.group(2)!;
  return '';
}

/// `Kotak ••1547` — the label for an account line.
///
/// The order is bank first, then the last four, because that is how the owner
/// reads it out loud ("Kotak fifteen forty-seven"). A tail with no known bank
/// keeps the tail alone rather than printing a guessed name.
///
/// [tail] is whatever the transaction stored: `XX1547`, `*3202`, `7435`. Only the
/// digits are kept, and only the last four of them, so a full account number that
/// leaked into the field cannot be printed in full.
String accountLabel({String? bank, String? tail}) {
  final String digits = (tail ?? '').replaceAll(RegExp(r'[^0-9]'), '');
  final String last4 = digits.length <= 4 ? digits : digits.substring(digits.length - 4);
  final String name = (bank ?? '').trim();
  if (name.isEmpty) {
    // No bank: show the tail in the same shape an account number is written, so
    // an unresolved row still looks like an account and not like a lost string.
    return last4.isEmpty ? 'Account' : 'Account ••$last4';
  }
  if (last4.isEmpty) return name;
  return '$name ••$last4';
}


/// Bank names that appear in the message body when the sender brand is missing.
///
/// A message forwarded through a new DLT header or a personal-looking short code
/// still says "HDFC Bank" or "ICICI Bank" in its text. Ordered longest-first so
/// "IDFC FIRST" wins over a shorter alias and "AU Small Finance" over "AU".
final List<(RegExp, String)> _kBodyBanks = <(RegExp, String)>[
  (RegExp(r'\bidfc\s+first\b', caseSensitive: false), 'IDFC First'),
  (RegExp(r'\bstate\s+bank\s+of\s+india\b|\bsbi\b', caseSensitive: false), 'SBI'),
  (RegExp(r'\bhdfc\b', caseSensitive: false), 'HDFC'),
  (RegExp(r'\bicici\b', caseSensitive: false), 'ICICI'),
  (RegExp(r'\bkotak\b', caseSensitive: false), 'Kotak'),
  (RegExp(r'\baxis\b', caseSensitive: false), 'Axis'),
  (RegExp(r'\byes\s+bank\b', caseSensitive: false), 'Yes Bank'),
  (RegExp(r'\brbl\b', caseSensitive: false), 'RBL'),
  (RegExp(r'\bindusind\b', caseSensitive: false), 'IndusInd'),
  (RegExp(r'\bequitas\b', caseSensitive: false), 'Equitas'),
  (RegExp(r'\bslice\b', caseSensitive: false), 'slice'),
  (RegExp(r'\bpaytm\b', caseSensitive: false), 'Paytm'),
  (RegExp(r'\bjupiter\b', caseSensitive: false), 'Jupiter'),
  (RegExp(r'\bamex\b|\bamerican\s+express\b', caseSensitive: false), 'Amex'),
  (RegExp(r'\bfederal\b', caseSensitive: false), 'Federal'),
  (RegExp(r'\bcanara\b', caseSensitive: false), 'Canara'),
  (RegExp(r'\bpunjab\s+national\b|\bpnb\b', caseSensitive: false), 'PNB'),
  (RegExp(r'\bunion\s+bank\b', caseSensitive: false), 'Union'),
  (RegExp(r'\bbank\s+of\s+baroda\b|\bbob\b', caseSensitive: false), 'BOB'),
  (RegExp(r'\bau\s+small\s+finance\b', caseSensitive: false), 'AU'),
  (RegExp(r'\bsbm\s+bank\b', caseSensitive: false), 'SBM Bank'),
  (RegExp(r'\bindian\s+bank\b', caseSensitive: false), 'Indian Bank'),
  (RegExp(r'\bbank\s+of\s+india\b', caseSensitive: false), 'Bank of India'),
  (RegExp(r'\bindian\s+overseas\b', caseSensitive: false), 'Indian Overseas'),
  (RegExp(r'\bcentral\s+bank\b', caseSensitive: false), 'Central Bank'),
  (RegExp(r'\buco\s+bank\b', caseSensitive: false), 'UCO'),
  (RegExp(r'\bjupiter\b', caseSensitive: false), 'Jupiter'),
];

/// The bank named inside a message body, or null when no known name appears.
String? bankFromBody(String body) {
  for (final (RegExp re, String name) in _kBodyBanks) {
    if (re.hasMatch(body)) return name;
  }
  return null;
}

/// The stable identity of an account row for custom labels.
String accountKeyOf({String? bank, String? tail, String? instrument}) {
  final String digits = (tail ?? '').replaceAll(RegExp(r'[^0-9]'), '');
  final String last4 = digits.length <= 4 ? digits : digits.substring(digits.length - 4);
  final String b = (bank ?? '').trim().toLowerCase();
  final String inst = (instrument ?? '').trim().toLowerCase();
  return '$b|$last4|$inst';
}
