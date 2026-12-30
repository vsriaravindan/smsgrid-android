/// On-device offer and coupon extraction from promotional SMS.
///
/// Microsoft SMS Organizer fetched an Offers feed from the web; SMSGrid keeps
/// its no-network promise and lifts the useful part out of the messages already
/// on the phone: the coupon code, what it is for, when it expires and the link
/// the merchant printed.
library;

import 'extract.dart' show parseDate;
import 'links.dart' show extractLinks;
import 'sender_key.dart' show senderBrand;

class OfferSms {
  const OfferSms({
    required this.messageId,
    required this.sender,
    required this.brand,
    required this.code,
    required this.title,
    required this.category,
    this.expiresAt,
    this.url,
    required this.receivedAt,
    required this.fingerprint,
  });

  final int messageId;
  final String sender;
  final String brand;
  final String code;
  final String title;
  final String category;
  final int? expiresAt;
  final String? url;
  final int receivedAt;
  final String fingerprint;

  bool isExpired(int nowMs) => expiresAt != null && expiresAt! < nowMs;
}

final RegExp _explicitCodeRe = RegExp(
  r'''\b(?:coupon|promo|offer|voucher|discount|gift|referral)\s*code\s*(?:is|:|-)?\s*([A-Za-z0-9][A-Za-z0-9_-]{3,19})\b''',
  caseSensitive: false,
);
final RegExp _useCodeRe = RegExp(
  r'''\buse\s+(?:the\s+)?(?:code|coupon)?\s*[:#-]?\s*([A-Z0-9][A-Z0-9_-]{3,19})\b''',
);
final RegExp _genericCodeRe = RegExp(
  r'''\bcode\s*(?:is|:|-)?\s*([A-Z0-9][A-Z0-9_-]{3,19})\b''',
  caseSensitive: false,
);
final RegExp _promoWordRe = RegExp(
  r'\b(?:offer|off|discount|coupon|promo|deal|sale|cashback|voucher|save|free|win|bonus|flat)\b',
  caseSensitive: false,
);
final RegExp _otpWordRe = RegExp(
  r'\b(?:otp|o\.t\.p|verification|passcode|login|password|one[- ]time)\b',
  caseSensitive: false,
);
final RegExp _expiryHintRe = RegExp(
  r'''\b(?:valid\s+(?:till|until|up\s?to|upto)|expires?|expiry|offer\s+ends?|ends?\s+(?:on|today|tomorrow)|last\s+day|till)\b''',
  caseSensitive: false,
);

bool _looksLikeCouponCode(String token) {
  if (token.length < 4 || token.length > 20) return false;
  if (!RegExp(r'[A-Za-z]').hasMatch(token)) return false; // OTPs are digits
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_-]*$').hasMatch(token)) return false;
  // A word with lowercase letters after the first character is prose, not a code.
  final bool hasUpper = RegExp(r'[A-Z]').hasMatch(token);
  final bool hasDigit = RegExp(r'[0-9]').hasMatch(token);
  if (!hasUpper && !hasDigit) return false;
  if (token.toUpperCase() == token) return true;
  return hasDigit && hasUpper;
}

String? _findCouponCode(String body) {
  if (_otpWordRe.hasMatch(body)) return null;
  for (final RegExp re in <RegExp>[_explicitCodeRe, _useCodeRe]) {
    for (final RegExpMatch m in re.allMatches(body)) {
      final String token = m.group(1)!;
      if (_looksLikeCouponCode(token)) return token.toUpperCase();
    }
  }
  if (!_promoWordRe.hasMatch(body)) return null;
  for (final RegExpMatch m in _genericCodeRe.allMatches(body)) {
    final String token = m.group(1)!;
    if (_looksLikeCouponCode(token)) return token.toUpperCase();
  }
  return null;
}

String _offerCategory(String body) {
  final String low = body.toLowerCase();
  if (RegExp(r'\b(?:food|restaurant|swiggy|zomato|domino|pizza|burger|cafe|coffee|'
          r'grocer|blinkit|zepto|bigbasket|instamart)\b')
      .hasMatch(low)) {
    return 'food';
  }
  if (RegExp(r'\b(?:flight|hotel|train|bus|travel|trip|holiday|redbus|ixigo|'
          r'makemytrip|goibibo|oyo|cab|uber|ola)\b')
      .hasMatch(low)) {
    return 'travel';
  }
  if (RegExp(r'\b(?:movie|concert|event|show|entertainment|netflix|prime|'
          r'hotstar|spotify|bookmyshow|pvr|inox)\b')
      .hasMatch(low)) {
    return 'entertainment';
  }
  if (RegExp(r'\b(?:bill|recharge|electricity|water|gas|broadband|dth|mobile|'
          r'postpaid|prepaid|insurance|loan|credit card)\b')
      .hasMatch(low)) {
    return 'bills';
  }
  if (RegExp(r'\b(?:shop|shopping|amazon|flipkart|myntra|ajio|meesho|nykaa|'
          r'croma|store|mall|fashion|electronics)\b')
      .hasMatch(low)) {
    return 'shopping';
  }
  return 'others';
}

String _offerBrand(String sender, String body) {
  final String low = body.toLowerCase();
  const Map<String, String> brands = <String, String>{
    'swiggy': 'Swiggy', 'zomato': 'Zomato', 'amazon': 'Amazon', 'flipkart': 'Flipkart',
    'myntra': 'Myntra', 'ajio': 'AJIO', 'meesho': 'Meesho', 'nykaa': 'Nykaa',
    'domino': "Domino's", 'pizza': 'Pizza', 'kfc': 'KFC', 'mcdonald': "McDonald's",
    'blinkit': 'Blinkit', 'zepto': 'Zepto', 'bigbasket': 'BigBasket',
    'uber': 'Uber', 'ola': 'Ola', 'rapido': 'Rapido', 'redbus': 'RedBus',
    'ixigo': 'ixigo', 'makemytrip': 'MakeMyTrip', 'goibibo': 'Goibibo',
    'bookmyshow': 'BookMyShow', 'pvr': 'PVR', 'inox': 'INOX',
    'netflix': 'Netflix', 'hotstar': 'Hotstar', 'spotify': 'Spotify',
    'jio': 'Jio', 'airtel': 'Airtel', 'vi ': 'Vi', 'bsnl': 'BSNL',
    'cred': 'CRED', 'phonepe': 'PhonePe', 'paytm': 'Paytm', 'slice': 'Slice',
    'croma': 'Croma', 'ikea': 'IKEA', 'decathlon': 'Decathlon',
  };
  for (final MapEntry<String, String> e in brands.entries) {
    if (low.contains(e.key)) return e.value;
  }
  final String brand = senderBrand(sender).split(RegExp(r'[^A-Za-z0-9]')).first;
  if (brand.trim().isEmpty) return 'Offer';
  final String clean = brand.replaceAll(RegExp(r'[0-9]+$'), '');
  if (clean.isEmpty) return brand;
  return clean[0].toUpperCase() + clean.substring(1).toLowerCase();
}

String _offerTitle(String body) {
  final String oneLine = body
      .replaceAll(RegExp(r'https?://\S+|www\.\S+', caseSensitive: false), '')
      .replaceAll(RegExp(r'[\u200B-\u200D\uFEFF]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (oneLine.length <= 100) return oneLine;
  return '${oneLine.substring(0, 99)}…';
}

/// Parse one promotional SMS as an offer; null when there is no coupon code.
OfferSms? extractOffer({
  required int messageId,
  required String sender,
  required String body,
  required int receivedAt,
}) {
  if (body.trim().isEmpty) return null;
  final String? code = _findCouponCode(body);
  if (code == null) return null;
  int? expires;
  final RegExpMatch? hint = _expiryHintRe.firstMatch(body);
  if (hint != null) {
    final String window = body.substring(hint.start);
    expires = parseDate(window, now: DateTime.fromMillisecondsSinceEpoch(receivedAt));
  }
  // A date anywhere in a promotional message is usually the offer end.
  expires ??= parseDate(body, now: DateTime.fromMillisecondsSinceEpoch(receivedAt));
  if (expires != null && expires < receivedAt) expires = null;
  final List<String> links = extractLinks(body);
  return OfferSms(
    messageId: messageId,
    sender: sender,
    brand: _offerBrand(sender, body),
    code: code,
    title: _offerTitle(body),
    category: _offerCategory(body),
    expiresAt: expires,
    url: links.isEmpty ? null : links.first,
    receivedAt: receivedAt,
    fingerprint: '${code.toUpperCase()}|$receivedAt',
  );
}

const List<String> kOfferCategories = <String>[
  'all',
  'food',
  'shopping',
  'travel',
  'bills',
  'entertainment',
  'others',
];

String offerCategoryLabel(String key) {
  switch (key) {
    case 'food':
      return 'Food';
    case 'shopping':
      return 'Shopping';
    case 'travel':
      return 'Travel';
    case 'bills':
      return 'Bills';
    case 'entertainment':
      return 'Events';
    case 'others':
      return 'Others';
    default:
      return 'All';
  }
}
