/// Small shared widgets: category chip, sender avatar, money/date formatting.
library;

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../ui/theme.dart';

final NumberFormat _inr = NumberFormat.currency(
  locale: 'en_IN',
  symbol: '₹',
  decimalDigits: 0,
);
final NumberFormat _inrPaise = NumberFormat.currency(
  locale: 'en_IN',
  symbol: '₹',
  decimalDigits: 2,
);

/// Compact rupee amount: whole rupees unless the value has paise.
String money(num value, {bool forcePaise = false}) {
  if (value == value.roundToDouble() && !forcePaise) {
    return _inr.format(value).replaceAll('.00', '');
  }
  return _inrPaise.format(value);
}

String signedMoney(num value) {
  final String prefix = value >= 0 ? '+' : '−';
  return '$prefix${money(value.abs())}';
}

/// "3 hours ago", "in 2 days", "Yesterday".
String relativeTime(int epochMs, {int? nowMs}) {
  final DateTime then = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(
      nowMs ?? DateTime.now().millisecondsSinceEpoch);
  final Duration diff = now.difference(then);
  final bool past = !diff.isNegative;
  final Duration magnitude = diff.abs();

  if (magnitude.inMinutes < 1) return 'just now';
  if (magnitude.inMinutes < 60) {
    final int m = magnitude.inMinutes;
    return past ? '${m}m ago' : 'in ${m}m';
  }
  if (magnitude.inHours < 24) {
    final int h = magnitude.inHours;
    return past ? '${h}h ago' : 'in ${h}h';
  }
  if (magnitude.inDays == 1) return past ? 'Yesterday' : 'Tomorrow';
  if (magnitude.inDays < 7) {
    final int d = magnitude.inDays;
    return past ? '${d}d ago' : 'in ${d}d';
  }
  return DateFormat('d MMM').format(then);
}

/// Absolute date for detail rows and expiry stamps.
String absoluteTime(int epochMs) => DateFormat('d MMM yyyy, h:mm a').format(
      DateTime.fromMillisecondsSinceEpoch(epochMs),
    );

String dayLabel(int epochMs) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now = DateTime.now();
  final DateTime today = DateTime(now.year, now.month, now.day);
  final DateTime that = DateTime(d.year, d.month, d.day);
  final int delta = today.difference(that).inDays;
  if (delta == 0) return 'Today';
  if (delta == 1) return 'Yesterday';
  return DateFormat('d MMM').format(d);
}

/// A coloured pill naming the category.
class CategoryChip extends StatelessWidget {
  const CategoryChip(this.category, {super.key, this.dense = false});

  final String category;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final Color color = categoryColor(category);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: dense ? 6 : 8, vertical: dense ? 1 : 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        categoryLabel(category),
        style: TextStyle(
          fontSize: dense ? 10 : 11,
          fontWeight: FontWeight.w600,
          color: color,
          height: 1.3,
        ),
      ),
    );
  }
}

/// Initials disc for a sender.
class SenderAvatar extends StatelessWidget {
  const SenderAvatar({super.key, required this.address, required this.category, this.size = 40});

  final String address;
  final String category;
  final double size;

  String get _initials {
    final String cleaned = address.replaceAll(RegExp(r'[^A-Za-z0-9]'), ' ').trim();
    if (cleaned.isEmpty) return '#';
    final List<String> parts = cleaned.split(RegExp(r'\s+'));
    if (parts.length >= 2) {
      return (parts[0].substring(0, 1) + parts[1].substring(0, 1)).toUpperCase();
    }
    final String one = parts.first;
    return one.length >= 2 ? one.substring(0, 2).toUpperCase() : one.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final Color color = categoryColor(category);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        _initials,
        style: TextStyle(
          fontSize: size * 0.36,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

/// Friendly name for a sender address.
String senderLabel(String address) {
  if (address.isEmpty) return 'Unknown';
  final RegExpMatch? shortcode = RegExp(r'^(?:[A-Z]{2})-([A-Z]+)$').firstMatch(address);
  if (shortcode != null) {
    final String name = shortcode.group(1)!;
    return _titleCase(name);
  }
  final String digits = address.replaceAll(RegExp(r'\D'), '');
  if (digits.length >= 10) return address;
  return _titleCase(address);
}

String _titleCase(String value) {
  final String lower = value.toLowerCase();
  return lower.isEmpty ? lower : lower[0].toUpperCase() + lower.substring(1);
}

/// Centred empty state used by every list.
class EmptyState extends StatelessWidget {
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: (dark ? Colors.white : Colors.black).withValues(alpha: 0.05),
                borderRadius: BorderRadius.circular(18),
              ),
              child: Icon(icon, size: 30, color: dark ? Colors.white54 : Colors.black45),
            ),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            Text(
              message,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.45,
                color: dark ? Colors.white60 : const Color(0xFF5C6270),
              ),
            ),
            if (action != null) ...<Widget>[const SizedBox(height: 18), action!],
          ],
        ),
      ),
    );
  }
}
