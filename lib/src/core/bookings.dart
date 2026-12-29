/// Bookings and outings found in SMS: BookMyShow, District, RedBus, TicketNew,
/// IRCTC UTS and the other travel apps — beyond the dated rail/flight tickets
/// that already become travel reminders.
///
/// The owner's own backup is the specification for the wording:
///
///  * `Confirmed! Booking ID WPFJWG4 Click for ticket/s ... - BookMyShow`
///  * `Thank you for choosing redBus for your trip from Chennai to Thanjavur ...`
///  * `Food Order: Your order ID 154 from Vetri E-Square - Thanjavur is confirmed ... -DISTRICT`
///  * `Hi, your food order for Vetri E-Square - Thanjavur is confirmed. Order No:894 ... -Ticketnew`
///  * `Unreserved Ticket with Reference ID 5681238826374293 is booked ... IR-CRIS`
///
/// Pure Dart: no Flutter imports, so the store, the migration backfill and the
/// tests all share one parser.
library;

import 'extract.dart' show parseDate;
import 'money.dart' show normalizeSmsBody;
import 'links.dart' show extractLinks;

/// A booking/outing that is not a dated travelling journey.
class Booking {
  const Booking({
    required this.brand,
    required this.category,
    this.ref,
    this.detail,
    this.from,
    this.to,
    this.url,
    this.eventAt,
  });

  /// Display brand: BookMyShow, RedBus, District, TicketNew, IRCTC UTS, …
  final String brand;

  /// movie | bus | train | flight | food | event | travel
  final String category;

  /// Booking ID / Order No / Reference ID, when the SMS carries one.
  final String? ref;

  /// Venue, merchant, F&B order — the human line under the title.
  final String? detail;

  final String? from;
  final String? to;

  /// First link in the message (ticket, invoice, directions).
  final String? url;

  /// Show/event/trip instant when the SMS states one in the future.
  final int? eventAt;

  String get title {
    final String r = (ref ?? '').trim();
    if (r.isEmpty) return brand;
    if (brand == 'BookMyShow') return '$brand · Booking ID $r';
    return '$brand · $r';
  }

  /// Stable identity: the same booking restated by two senders (BookMyShow
  /// sends the same booking from two short codes) folds into one row.
  String get fingerprint {
    final String b = brand.toLowerCase();
    final String r = (ref ?? '').trim().toUpperCase();
    if (r.isNotEmpty) return '$b|$r';
    return '$b|${(detail ?? '').toLowerCase()}|${(from ?? '').toLowerCase()}>${(to ?? '').toLowerCase()}';
  }
}

const Map<String, String> _otherBrands = <String, String>{
  'makemytrip': 'MakeMyTrip',
  'make my trip': 'MakeMyTrip',
  'goibibo': 'Goibibo',
  'ixigo': 'ixigo',
  'cleartrip': 'Cleartrip',
  'easemytrip': 'EaseMyTrip',
  'confirmtkt': 'ConfirmTkt',
  'yatra': 'Yatra',
  'abhibus': 'AbhiBus',
  'indigo': 'IndiGo',
  'air india': 'Air India',
  'airindia': 'Air India',
  'spicejet': 'SpiceJet',
  'akasa': 'Akasa Air',
  'vistara': 'Vistara',
};

final RegExp _otpRe = RegExp(
  r'\botp\b|one[- ]time password|verification code|login code|valid for \d+ min',
  caseSensitive: false,
);
final RegExp _dateCueRe = RegExp(
  r'\b\d{1,2}[\s/-](?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*[\s,/-]+\d{2,4}\b'
  r'|\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*\s+\d{1,2}\b'
  r'|\b\d{1,2}[-/]\d{1,2}[-/]\d{2,4}\b'
  r'|\b(?:today|tomorrow|tonight|day\s+after)\b',
  caseSensitive: false,
);

String? _firstUrl(String body) {
  final List<String> links = extractLinks(body);
  return links.isEmpty ? null : links.first;
}

/// A future instant only: a past date in a booking SMS is the booking, not an
/// event to remind about.
int? _eventAt(String text, int nowMs) {
  if (!_dateCueRe.hasMatch(text)) return null;
  final int? at = parseDate(
    text,
    now: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
    bias: 'future',
  );
  if (at == null || at <= nowMs) return null;
  return at;
}

String _cleanPlace(String raw) => raw
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceAll(RegExp(r'''[\s.,;:!\-\u2013]+$'''), '');

String _titlePlace(String raw) => _cleanPlace(raw)
    .split(' ')
    .map((String w) => w.isEmpty
        ? w
        : w[0].toUpperCase() + w.substring(1).toLowerCase())
    .join(' ');

/// Recognise a booking/outing in one SMS, or null when it is not one.
Booking? extractBooking({
  required String sender,
  required String body,
  required int nowMs,
}) {
  final String text = normalizeSmsBody(body);
  if (text.isEmpty) return null;
  final String s = sender.toUpperCase();
  final String lower = text.toLowerCase();
  final String? url = _firstUrl(text);
  final int? eventAt = _eventAt(text, nowMs);

  // ---- BookMyShow: movie / event tickets -----------------------------------
  if (s.contains('BMSHOW') || lower.contains('bookmyshow')) {
    if (_otpRe.hasMatch(lower)) return null;
    final RegExpMatch? ref =
        RegExp(r'booking\s*id\s*[:#]?\s*([A-Z0-9]{4,14})', caseSensitive: false)
            .firstMatch(text);
    final bool confirmed =
        RegExp(r'\bconfirmed\b', caseSensitive: false).hasMatch(lower) || ref != null;
    if (!confirmed) return null;
    final RegExpMatch? fnb = RegExp(
      r'F\s*&\s*B\s*Order\s*ID\s*[:#]?\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(text);
    final bool isEvent =
        RegExp(r'\b(?:event|concert|live|play|standup|stand-up)\b', caseSensitive: false)
            .hasMatch(lower);
    return Booking(
      brand: 'BookMyShow',
      category: isEvent ? 'event' : 'movie',
      ref: ref?.group(1)?.toUpperCase(),
      detail: fnb == null ? null : 'F&B order #${fnb.group(1)}',
      url: url,
      eventAt: eventAt,
    );
  }

  // ---- RedBus: route invoice / trip confirmation ---------------------------
  if (s.contains('REDBUS') || lower.contains('redbus')) {
    final RegExpMatch? route = RegExp(
      r'trip\s+from\s+([A-Za-z][A-Za-z .]{1,28}?)\s+to\s+([A-Za-z][A-Za-z .]{1,28}?)'
      r'(?=[.,;:!?]|\s+(?:on|for|click|via|book)\b|$)',
      caseSensitive: false,
    ).firstMatch(text);
    if (route == null) return null; // wallet/offer promos name no route
    final String from = _titlePlace(route.group(1)!);
    final String to = _titlePlace(route.group(2)!);
    final String? ref = RegExp(
      r'(?:booking|ticket)\s*(?:id|no\.?|number)\s*[:#]?\s*([A-Z0-9]{4,16})',
      caseSensitive: false,
    ).firstMatch(text)?.group(1)?.toUpperCase();
    return Booking(
      brand: 'RedBus',
      category: 'bus',
      ref: ref,
      detail: '$from → $to',
      from: from,
      to: to,
      url: url,
      eventAt: eventAt,
    );
  }

  // ---- District (Zomato's dining / movies / events app) -------------------
  if (s.contains('DSTRKT') || lower.contains('district')) {
    if (_otpRe.hasMatch(lower) ||
        RegExp(r'money balance|updated balance|successful\.\s*updated', caseSensitive: false)
            .hasMatch(lower)) {
      return null;
    }
    final RegExpMatch? food = RegExp(
      r'order\s+id\s*[:#]?\s*(\d+)\s+from\s+(.+?)\s+is\s+confirmed',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(text);
    if (food != null) {
      return Booking(
        brand: 'District',
        category: 'food',
        ref: food.group(1),
        detail: _cleanPlace(food.group(2)!),
        url: url,
        eventAt: eventAt,
      );
    }
    final bool bookingish =
        RegExp(r'\b(?:booking|booked|ticket|table|reservation|reserved|confirmed)\b',
                caseSensitive: false)
            .hasMatch(lower);
    final String? ref = RegExp(
      r'(?:order|booking|table|ticket|reservation)\s*(?:id|no\.?|number)?\s*[:#]?\s*([A-Z0-9-]{3,16})',
      caseSensitive: false,
    ).firstMatch(text)?.group(1)?.toUpperCase();
    if (!bookingish || ref == null) return null;
    final bool isFood = RegExp(r'\b(?:table|dine|restaurant|reservation)\b', caseSensitive: false)
        .hasMatch(lower);
    final bool isMovie = RegExp(r'\b(?:movie|cinema|show|ticket)\b', caseSensitive: false)
        .hasMatch(lower);
    return Booking(
      brand: 'District',
      category: isFood ? 'food' : (isMovie ? 'movie' : 'event'),
      ref: ref,
      url: url,
      eventAt: eventAt,
    );
  }

  // ---- TicketNew: food-and-screen orders -----------------------------------
  if (s.contains('TKTNEW') || lower.contains('ticketnew')) {
    if (_otpRe.hasMatch(lower)) return null;
    final RegExpMatch? order = RegExp(
      r'(?:your\s+)?(?:food\s+)?order\s+for\s+(.+?)\s+is\s+confirmed',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(text);
    final String? ref = RegExp(
      r'order\s*(?:no\.?|number|id)\s*[:#]?\s*(\d+)',
      caseSensitive: false,
    ).firstMatch(text)?.group(1);
    if (order == null && ref == null) return null;
    return Booking(
      brand: 'TicketNew',
      category: 'food',
      ref: ref,
      detail: order == null ? null : _cleanPlace(order.group(1)!),
      url: url,
      eventAt: eventAt,
    );
  }

  // ---- IRCTC UTS unreserved tickets (the dated chart SMS is already a reminder)
  final RegExpMatch? uts = RegExp(
    r'Unreserved\s+Ticket\s+with\s+Reference\s+ID\s+(\d+)\s+is\s+booked',
    caseSensitive: false,
  ).firstMatch(text);
  if (uts != null) {
    return Booking(
      brand: 'IRCTC UTS',
      category: 'train',
      ref: uts.group(1),
      detail: 'Unreserved ticket',
      url: url,
      eventAt: null,
    );
  }

  // ---- Other travel apps without a dated journey ---------------------------
  String? other;
  for (final MapEntry<String, String> e in _otherBrands.entries) {
    if (s.contains(e.key.toUpperCase().replaceAll(' ', '')) || lower.contains(e.key)) {
      other = e.value;
      break;
    }
  }
  if (other != null) {
    if (_otpRe.hasMatch(lower) ||
        RegExp(r'\b(?:cancelled|canceled|refund|offer|sale|cashback|discount|coupon|promo)\b',
                caseSensitive: false)
            .hasMatch(lower)) {
      return null;
    }
    final bool bookingish = RegExp(
      r'\b(?:booking|booked|confirmed|ticket|pnr|invoice|itinerary)\b',
      caseSensitive: false,
    ).hasMatch(lower);
    if (!bookingish) return null;
    final String? ref = RegExp(
          r'(?:booking\s*(?:id|ref|reference|no\.?|number)|pnr|ticket\s*(?:no\.?|number|id)?)\s*[:#-]?\s*([A-Z0-9]{4,16})',
          caseSensitive: false,
        ).firstMatch(text)?.group(1)?.toUpperCase() ??
        RegExp(r'\bPNR\s*[:#-]?\s*([0-9]{8,12})\b', caseSensitive: false)
            .firstMatch(text)
            ?.group(1);
    final RegExpMatch? route = RegExp(
      r'\bfrom\s+([A-Za-z][A-Za-z .]{1,24}?)\s+to\s+([A-Za-z][A-Za-z .]{1,24}?)(?=[.,;:!?]|\s|$)',
      caseSensitive: false,
    ).firstMatch(text);
    if (ref == null && route == null && eventAt == null) return null;
    final String low = other.toLowerCase();
    final String category = low.contains('bus')
        ? 'bus'
        : (low.contains('indigo') ||
                low.contains('air') ||
                low.contains('vistara') ||
                low.contains('spicejet') ||
                low.contains('akasa'))
            ? 'flight'
            : 'travel';
    final String? from = route == null ? null : _titlePlace(route.group(1)!);
    final String? to = route == null ? null : _titlePlace(route.group(2)!);
    return Booking(
      brand: other,
      category: category,
      ref: ref,
      detail: (from != null && to != null) ? '$from → $to' : null,
      from: from,
      to: to,
      url: url,
      eventAt: eventAt,
    );
  }

  return null;
}
