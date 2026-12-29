/// Shared look for booking cards (BookMyShow, RedBus, District, TicketNew,
/// IRCTC UTS, travel apps) used by the inbox board sheet and the Tracker's
/// Trips tab.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import 'design.dart';
import 'format.dart';

/// Brand/category glyph and colour. Train is the amber of the IRCTC banner;
/// bus teal; cinema pink; dining/events violet; flights blue.
IconData bookingIcon(String brand, String category) {
  final String b = brand.toLowerCase();
  if (b.contains('irctc')) return Icons.train_rounded;
  if (b.contains('redbus') || b.contains('abhibus')) return Icons.directions_bus_rounded;
  if (b.contains('bookmyshow')) return Icons.local_movies_rounded;
  if (b.contains('ticketnew')) {
    return category == 'food' ? Icons.restaurant_rounded : Icons.local_activity_rounded;
  }
  if (b.contains('district')) {
    return category == 'food' ? Icons.restaurant_rounded : Icons.local_activity_rounded;
  }
  switch (category) {
    case 'movie':
      return Icons.local_movies_rounded;
    case 'bus':
      return Icons.directions_bus_rounded;
    case 'train':
      return Icons.train_rounded;
    case 'flight':
      return Icons.flight_takeoff_rounded;
    case 'food':
      return Icons.restaurant_rounded;
    case 'event':
      return Icons.local_activity_rounded;
    default:
      return Icons.confirmation_number_rounded;
  }
}

Color bookingColor(Skin skin, String brand, String category) {
  final String b = brand.toLowerCase();
  if (b.contains('irctc') || category == 'train') return skin.warning;
  if (b.contains('redbus') || b.contains('abhibus') || category == 'bus') return skin.accent;
  if (b.contains('bookmyshow') || category == 'movie') return const Color(0xFFF472B6);
  if (b.contains('district') || b.contains('ticketnew') || category == 'food' || category == 'event') {
    return const Color(0xFFA78BFA);
  }
  if (category == 'flight') return const Color(0xFF60A5FA);
  return skin.accent2;
}

/// "today", "tomorrow", "in N days" for an event instant.
String bookingCountdown(int dueMs, {required int nowMs}) {
  final DateTime due = DateTime.fromMillisecondsSinceEpoch(dueMs);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final int days = DateTime(due.year, due.month, due.day)
      .difference(DateTime(now.year, now.month, now.day))
      .inDays;
  if (days <= 0) return 'today';
  if (days == 1) return 'tomorrow';
  return 'in $days days';
}

/// Title line for a booking row: "BookMyShow · Booking ID XYZ", "RedBus ·
/// Chennai → Thanjavur", "District · 154".
String bookingTitle(Map<String, Object?> row) {
  final String brand = '${row['brand'] ?? 'Booking'}';
  final String ref = '${row['ref'] ?? ''}'.trim();
  final String from = '${row['from_place'] ?? ''}'.trim();
  final String to = '${row['to_place'] ?? ''}'.trim();
  if (ref.isNotEmpty) {
    if (brand == 'BookMyShow') return '$brand · Booking ID $ref';
    return '$brand · $ref';
  }
  if (from.isNotEmpty && to.isNotEmpty) return '$brand · $from → $to';
  return brand;
}

/// One booking/outing, with the actions that apply to it:
/// View SMS always; Open when the SMS carried a link; Remind me when the caller
/// allows creating a one-off reminder (Tracker).
class BookingCard extends StatelessWidget {
  const BookingCard({
    super.key,
    required this.row,
    required this.skin,
    required this.onViewSms,
    this.onOpen,
    this.onRemind,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final VoidCallback onViewSms;
  final VoidCallback? onOpen;
  final VoidCallback? onRemind;

  @override
  Widget build(BuildContext context) {
    final String brand = '${row['brand'] ?? 'Booking'}';
    final String category = '${row['category'] ?? 'other'}';
    final String detail = '${row['detail'] ?? ''}'.trim();
    final String from = '${row['from_place'] ?? ''}'.trim();
    final String to = '${row['to_place'] ?? ''}'.trim();
    final String url = '${row['url'] ?? ''}'.trim();
    final int? eventAt = (row['event_at'] as num?)?.toInt();
    final int received = ((row['received_at'] as num?) ?? 0).toInt();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Color accent = bookingColor(skin, brand, category);
    final String title = bookingTitle(row);
    final List<String> bits = <String>[
      if (detail.isNotEmpty && detail != '$from → $to') detail,
      if (from.isNotEmpty && to.isNotEmpty) '$from → $to',
      if (eventAt != null && eventAt > 0)
        '${istDateTimeLabel(eventAt)} · ${bookingCountdown(eventAt, nowMs: now)}'
      else if (received > 0)
        'Confirmed ${istDateLabel(received)}',
    ];

    return Glass(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      glow: accent.withValues(alpha: 0.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(color: accent.withValues(alpha: 0.3)),
                ),
                child: Icon(bookingIcon(brand, category), size: 18, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.text, size: 13, weight: FontWeight.w600, height: 1.25),
                    ),
                    if (bits.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        bits.join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(
                          eventAt != null ? accent : skin.textFaint,
                          size: 11,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              _PillAction(label: 'View SMS', color: accent, onTap: onViewSms),
              if (url.isNotEmpty && onOpen != null)
                _PillAction(label: 'Open link', color: accent, onTap: onOpen!),
              if (onRemind != null)
                _PillAction(label: 'Remind me', color: accent, onTap: onRemind!),
            ],
          ),
        ],
      ),
    );
  }
}

class _PillAction extends StatelessWidget {
  const _PillAction({required this.label, required this.color, required this.onTap});

  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color.withValues(alpha: 0.30)),
        ),
        child: Text(
          label,
          style: Typo.body(color, size: 10.5, weight: FontWeight.w600, height: 1.2),
        ),
      ),
    );
  }
}
