/// The visual system: one accent, hairline borders, five category hues.
///
/// Kept as plain Material 3 theming rather than a bespoke widget library, so the
/// app looks like a modern Android app on the device it runs on.
library;

import 'package:flutter/material.dart';

/// Category hues shared by chips, avatars and the ledger.
const Map<String, Color> kCategoryColor = <String, Color>{
  'personal': Color(0xFF5B8DEF),
  'transaction': Color(0xFF1E9E6A),
  'order': Color(0xFFE0912F),
  'promotion': Color(0xFFB45BD8),
  'spam': Color(0xFFE05252),
};

/// Singular label for a category, matching the reference UI.
const Map<String, String> kCategoryLabel = <String, String>{
  'personal': 'Personal',
  'transaction': 'Transaction',
  'order': 'Order',
  'promotion': 'Promotion',
  'spam': 'Spam',
};

const Color kAccent = Color(0xFF4B5BD6);

Color categoryColor(String category) => kCategoryColor[category] ?? const Color(0xFF7A7A7A);

String categoryLabel(String category) => kCategoryLabel[category] ?? category;

ThemeData buildTheme(Brightness brightness) {
  final bool dark = brightness == Brightness.dark;
  final ColorScheme scheme = ColorScheme.fromSeed(
    seedColor: kAccent,
    brightness: brightness,
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: dark ? const Color(0xFF0F1216) : const Color(0xFFF6F7F9),
    appBarTheme: AppBarTheme(
      backgroundColor: dark ? const Color(0xFF161A20) : Colors.white,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w600,
        letterSpacing: -0.3,
        color: dark ? Colors.white : const Color(0xFF16181D),
      ),
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      margin: EdgeInsets.zero,
      color: dark ? const Color(0xFF161A20) : Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: dark ? const Color(0xFF262B33) : const Color(0xFFE7E9EE)),
      ),
    ),
    listTileTheme: const ListTileThemeData(
      contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 6),
    ),
    dividerTheme: DividerThemeData(
      color: dark ? const Color(0xFF232830) : const Color(0xFFEDEFF3),
      thickness: 1,
      space: 1,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: dark ? const Color(0xFF161A20) : Colors.white,
      surfaceTintColor: Colors.transparent,
      indicatorColor: kAccent.withValues(alpha: 0.14),
      labelTextStyle: WidgetStateProperty.all(
        const TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
      ),
    ),
    chipTheme: ChipThemeData(
      side: BorderSide(color: dark ? const Color(0xFF2A3038) : const Color(0xFFE2E5EB)),
      backgroundColor: dark ? const Color(0xFF1B2028) : Colors.white,
      labelStyle: TextStyle(fontSize: 12.5, color: dark ? Colors.white70 : const Color(0xFF4A4F59)),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: dark ? const Color(0xFF1B2028) : Colors.white,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: dark ? const Color(0xFF2A3038) : const Color(0xFFE2E5EB)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: dark ? const Color(0xFF2A3038) : const Color(0xFFE2E5EB)),
      ),
    ),
  );
}
