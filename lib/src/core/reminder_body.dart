/// One-line reminder notification body built from the row the Store already
/// holds. Kept pure and outside Flutter so the scheduler and the headless ingest
/// engine render the same sentence.
library;

String _rupees(double value) {
  final bool whole = value == value.roundToDouble();
  final String raw = whole ? value.round().toString() : value.toStringAsFixed(2);
  final List<String> bits = raw.split('.');
  String intPart = bits.first;
  String sign = '';
  if (intPart.startsWith('-')) {
    sign = '-';
    intPart = intPart.substring(1);
  }
  String grouped;
  if (intPart.length <= 3) {
    grouped = intPart;
  } else {
    final String last3 = intPart.substring(intPart.length - 3);
    String rest = intPart.substring(0, intPart.length - 3);
    final List<String> chunks = <String>[];
    while (rest.length > 2) {
      chunks.insert(0, rest.substring(rest.length - 2));
      rest = rest.substring(0, rest.length - 2);
    }
    if (rest.isNotEmpty) chunks.insert(0, rest);
    grouped = '${chunks.join(',')},$last3';
  }
  final String frac = bits.length > 1 ? '.${bits[1]}' : '';
  return '$sign₹$grouped$frac';
}

String _clean(String? value, {int max = 90}) {
  final String text = (value ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
  if (text.length <= max) return text;
  return '${text.substring(0, max - 1)}…';
}

/// "Due 31 Dec, 9:00 am · ₹1,250 · HDFC Card bill · Notes…"
String reminderNotificationBody(
  Map<String, Object?> row, {
  required String dueText,
}) {
  final List<String> parts = <String>[];
  if (dueText.trim().isNotEmpty) parts.add(dueText.trim());
  final double? amount = (row['amount'] as num?)?.toDouble();
  if (amount != null && amount > 0) parts.add(_rupees(amount));

  final String kind = '${row['kind'] ?? ''}';
  final String coach = '${row['coach'] ?? ''}'.trim();
  final String seat = '${row['seat'] ?? ''}'.trim();
  if (coach.isNotEmpty || seat.isNotEmpty) {
    final List<String> travel = <String>[
      if (coach.isNotEmpty) 'Coach $coach',
      if (seat.isNotEmpty) 'Seat $seat',
    ];
    parts.add(travel.join(' · '));
  }
  final String from = '${row['from_code'] ?? ''}'.trim();
  final String to = '${row['to_code'] ?? ''}'.trim();
  if (kind == 'travel' && (from.isNotEmpty || to.isNotEmpty)) {
    parts.add('${from.isEmpty ? '—' : from} → ${to.isEmpty ? '—' : to}');
  }
  final String notes = _clean(row['notes'] as String?, max: 80);
  if (notes.isNotEmpty) parts.add(notes);
  return parts.isEmpty ? 'SMSGrid reminder' : parts.join(' · ');
}
