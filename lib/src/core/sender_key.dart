/// Who a message is really from, as opposed to what the operator wrote in the
/// `sender` field.
///
/// A DLT header has two parts that look alike and behave differently:
///
/// ```
///   AD-SLCBNK-T
///   └┬┘ └──┬─┘ └┬┘
///    │     │    └─ the SMS *category* the operator assigned. Load-bearing.
///    │     └────── the brand. This is who sent it.
///    └──────────── the carrier route for this short code. Says nothing.
/// ```
///
/// The operator prefix (`AD-`, `VM-`, `JX-`) changes per carrier and per
/// provisioning round, so one bank arrives under dozens of them: the owner's
/// corpus has SLCBNK split 23 ways, KOTAKB 20, ICICIT 11. Keying a conversation
/// on the raw address therefore produced 678 threads for 378 real senders, and
/// the owner reported it as "grouping from the same sender is not working".
///
/// The trailing letter must survive. `-T` is transactional (bank alerts), `-P`
/// is promotional (marketing) and `-S` is service. All 23 SLCBNK variants are
/// two senders, not one: merging `-P` cashback offers into the `-T` alerts
/// thread would bury a payment notification under marketing, which is the exact
/// failure this app exists to prevent.
///
/// A personal number is the opposite: `+91 98765 43210`, `919876543210` and
/// `9876543210` are one human, and the owner asked for that explicitly — "when
/// the contact is selected it should show all previous message from the same
/// number". So a mobile is keyed on its bare ten digits.
///
/// The key is stored (`threads.thread_key`, `messages.thread_key`) because SQL
/// cannot run this function: a conversation query has to be an indexed equality,
/// not a table scan in Dart.
library;

/// The two-letter DLT prefix is exactly two letters. Longer ones are part of the
/// brand (`HSBC-...`), and treating them as a prefix would key two brands
/// together.
final RegExp _dltRe = RegExp(r'^([A-Za-z]{2})-([A-Za-z0-9._&]+)(?:-([A-Za-z]))?$');

/// Whitespace and punctuation a phone number is written with.
final RegExp _phoneNoiseRe = RegExp(r'[\s()\-.]');

/// Bare digits, keeping `*` so a masked number stays distinguishable.
final RegExp _notPhoneRe = RegExp(r'[^0-9*]');

/// A ten-digit Indian mobile starts 6–9.
final RegExp _mobileRe = RegExp(r'^[6-9]\d{9}$');

/// The conversation key for [address].
///
/// Pure, total, and idempotent: `senderKey(senderKey(x)) == senderKey(x)` for
/// every string, which is what lets the migration run twice without moving
/// anything the second time.
String senderKey(String address) {
  final String raw = address.trim();
  if (raw.isEmpty) return raw;

  // Company / DLT header. The category letter is kept, the route is dropped.
  final RegExpMatch? dlt = _dltRe.firstMatch(raw);
  if (dlt != null) {
    final String brand = dlt.group(2)!;
    final String? category = dlt.group(3);
    return category == null ? brand : '$brand-${category.toUpperCase()}';
  }

  // Personal number, in any of the spellings a phone produces.
  final String digits = raw.replaceAll(_phoneNoiseRe, '').replaceAll(_notPhoneRe, '');
  if (digits.contains('*')) {
    // A number the phone itself masked (`+916****5813`). The stars are the only
    // thing that makes two masked numbers different people, so they stay.
    return digits;
  }
  if (digits.isEmpty) return raw;
  // `+91` / `91` country code, then the STD trunk `0`.
  if (digits.length == 12 && digits.startsWith('91')) {
    final String rest = digits.substring(2);
    if (_mobileRe.hasMatch(rest)) return rest;
  }
  if (digits.length == 11 && digits.startsWith('0')) {
    final String rest = digits.substring(1);
    if (_mobileRe.hasMatch(rest)) return rest;
  }
  if (digits.length == 10 && _mobileRe.hasMatch(digits)) return digits;
  // Anything else — a short code, a landline, an international number — is
  // already its own key once the punctuation is gone.
  return digits;
}

/// The brand part of a sender, with both the route and the category letter
/// removed. This is what a bank lookup keys on.
String senderBrand(String address) {
  final String raw = address.trim();
  final RegExpMatch? dlt = _dltRe.firstMatch(raw);
  if (dlt != null) return dlt.group(2)!;
  return raw;
}

/// The category letter of a DLT header, upper-cased, or null for a plain number.
String? senderCategoryLetter(String address) {
  final RegExpMatch? dlt = _dltRe.firstMatch(address.trim());
  final String? letter = dlt?.group(3);
  return letter?.toUpperCase();
}
