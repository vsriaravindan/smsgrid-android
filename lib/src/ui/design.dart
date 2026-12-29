/// The visual system: one palette, three typefaces, and the handful of
/// primitives every screen is built from.
///
/// The aesthetic is deliberate and consistent: a near-black field with two soft
/// light sources, surfaces that read as glass without the cost of a real blur,
/// a cyan-to-violet accent used sparingly for what is actionable, and tabular
/// numerals everywhere a number can change. Colour is *information* here — the
/// five category hues are the only saturated fills in the app — so a screen full
/// of colour means a screen full of signals.
///
/// Two rules kept this fast on a 2-vCPU box and both are load-bearing:
///   * no `BackdropFilter`. A real blur per card is a per-frame GPU cost; the
///     glass look comes from a gradient plus a 1px top highlight instead.
///   * no implicit `AnimatedOpacity` on list rows. Rows animate with a
///     single tween each, capped, and never in an infinite loop.
library;

import 'dart:math' as math;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';

import 'format.dart';

/// The canonical five categories, in display order.
const List<String> kCategoryOrder = <String>[
  'personal',
  'transaction',
  'order',
  'promotion',
  'spam',
];

const Map<String, String> kCategoryLabel = <String, String>{
  'personal': 'Personal',
  'transaction': 'Transaction',
  'order': 'Order',
  'promotion': 'Promotion',
  'spam': 'Spam',
};

String categoryLabel(String category) => kCategoryLabel[category] ?? category;

/// A resolved palette. One instance per theme; handed down through [SkinScope].
@immutable
/// Neon accents used for the Jio data space and sending (compose, send button,
/// outgoing bubbles). Kept separately from the calm base skin so neon is a
/// deliberate highlight, not the whole app.
class Neon {
  const Neon._();

  static const Color cyan = Color(0xFF00E5FF);
  static const Color violet = Color(0xFF8B5CFF);
  static const Color pink = Color(0xFFFF3D9A);
  static const Color amber = Color(0xFFFFC928);
  static const Color red = Color(0xFFFF2D6F);
  static const Color ink = Color(0xFF031016);

  static const LinearGradient sweep = LinearGradient(
    colors: <Color>[cyan, violet, pink],
    begin: Alignment.centerLeft,
    end: Alignment.centerRight,
  );
}

class Skin {
  const Skin({
    required this.dark,
    required this.bg,
    required this.bgDeep,
    required this.surface,
    required this.surfaceAlt,
    required this.line,
    required this.lineSoft,
    required this.text,
    required this.textDim,
    required this.textFaint,
    required this.accent,
    required this.accent2,
    required this.accent3,
    required this.positive,
    required this.warning,
    required this.danger,
    required this.category,
  });

  final bool dark;
  final Color bg;
  final Color bgDeep;
  final Color surface;
  final Color surfaceAlt;
  final Color line;
  final Color lineSoft;
  final Color text;
  final Color textDim;
  final Color textFaint;
  final Color accent;
  final Color accent2;
  final Color accent3;
  final Color positive;
  final Color warning;
  final Color danger;
  final Map<String, Color> category;

  Color categoryColor(String category) => this.category[category] ?? textDim;

  /// The accent as a sweep, for hairlines and the wordmark.
  LinearGradient get accentSweep => LinearGradient(
        colors: <Color>[accent, accent2],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      );

  /// The three-stop spectrum used for decorative rules.
  LinearGradient get spectrum => LinearGradient(
        colors: <Color>[accent, accent2, accent3],
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
      );

  static const Skin darkSkin = Skin(
    dark: true,
    bg: Color(0xFF070A11),
    bgDeep: Color(0xFF03050A),
    surface: Color(0xFF0D141F),
    surfaceAlt: Color(0xFF121B29),
    line: Color(0xFF1E2836),
    lineSoft: Color(0xFF151E2B),
    text: Color(0xFFE9EFFA),
    textDim: Color(0xFF9AA8BE),
    textFaint: Color(0xFF718094),
    accent: Color(0xFF56E1E6),
    accent2: Color(0xFFA78BFA),
    accent3: Color(0xFFF472B6),
    positive: Color(0xFF3ED598),
    warning: Color(0xFFFBBF24),
    danger: Color(0xFFFB7185),
    category: <String, Color>{
      'personal': Color(0xFF60A5FA),
      'transaction': Color(0xFF3ED598),
      'order': Color(0xFFFBBF24),
      'promotion': Color(0xFFC084FC),
      'spam': Color(0xFFFB7185),
    },
  );

  static const Skin lightSkin = Skin(
    dark: false,
    bg: Color(0xFFF3F5FA),
    bgDeep: Color(0xFFE9EDF5),
    surface: Color(0xFFFFFFFF),
    surfaceAlt: Color(0xFFF7F9FD),
    line: Color(0xFFDCE3EF),
    lineSoft: Color(0xFFE8EDF5),
    text: Color(0xFF0B1220),
    textDim: Color(0xFF52607A),
    textFaint: Color(0xFF6B7A93),
    accent: Color(0xFF0D8F97),
    accent2: Color(0xFF6D4AE0),
    accent3: Color(0xFFC026D3),
    positive: Color(0xFF059669),
    warning: Color(0xFFB45309),
    danger: Color(0xFFDC2626),
    category: <String, Color>{
      'personal': Color(0xFF2563EB),
      'transaction': Color(0xFF059669),
      'order': Color(0xFFB45309),
      'promotion': Color(0xFF7C3AED),
      'spam': Color(0xFFDC2626),
    },
  );
}

/// Hands the palette down the tree. Screens ask `SkinScope.of(context)` instead
/// of branching on `Theme.of(context).brightness`, which keeps every colour
/// decision in one file.
class SkinScope extends InheritedWidget {
  const SkinScope({super.key, required this.skin, required super.child});

  final Skin skin;

  static Skin of(BuildContext context) {
    final SkinScope? scope = context.dependOnInheritedWidgetOfExactType<SkinScope>();
    return scope?.skin ?? Skin.darkSkin;
  }

  @override
  bool updateShouldNotify(SkinScope oldWidget) => oldWidget.skin != skin;
}

/// The type scale.
///
/// Three families, each doing one job: Space Grotesk for display and numerals
/// (geometric, slightly technical), Inter for body (hinting on screens, neutral),
/// JetBrains Mono for codes and identifiers (unambiguous 0/O and 1/l).
class Typo {
  const Typo._();

  static const String sans = 'Inter';
  static const String display = 'SpaceGrotesk';
  static const String mono = 'JetBrainsMono';

  static const List<FontFeature> _tabular = <FontFeature>[FontFeature.tabularFigures()];

  static TextStyle hero(Color color, {double size = 34}) => TextStyle(
        fontFamily: display,
        fontSize: size,
        height: 1.02,
        fontWeight: FontWeight.w700,
        letterSpacing: -1.4,
        color: color,
        fontFeatures: _tabular,
      );

  static TextStyle title(Color color, {double size = 20, FontWeight weight = FontWeight.w700}) =>
      TextStyle(
        fontFamily: display,
        fontSize: size,
        height: 1.12,
        fontWeight: weight,
        letterSpacing: -0.6,
        color: color,
        fontFeatures: _tabular,
      );

  static TextStyle body(
    Color color, {
    double size = 14,
    FontWeight weight = FontWeight.w400,
    double height = 1.45,
    double tracking = -0.1,
  }) =>
      TextStyle(
        fontFamily: sans,
        fontSize: size,
        height: height,
        fontWeight: weight,
        letterSpacing: tracking,
        color: color,
      );

  static TextStyle label(Color color, {double size = 11.5, FontWeight weight = FontWeight.w600}) =>
      TextStyle(
        fontFamily: sans,
        fontSize: size,
        height: 1.2,
        fontWeight: weight,
        letterSpacing: 0.9,
        color: color,
      );

  static TextStyle num(
    Color color, {
    double size = 16,
    FontWeight weight = FontWeight.w600,
    double tracking = -0.4,
  }) =>
      TextStyle(
        fontFamily: display,
        fontSize: size,
        height: 1.1,
        fontWeight: weight,
        letterSpacing: tracking,
        color: color,
        fontFeatures: _tabular,
      );

  static TextStyle code(Color color, {double size = 15, FontWeight weight = FontWeight.w600}) =>
      TextStyle(
        fontFamily: mono,
        fontSize: size,
        height: 1.2,
        fontWeight: weight,
        letterSpacing: 1.2,
        color: color,
        fontFeatures: _tabular,
      );
}

/// Two soft light sources behind everything. Static, painted once.
class Aurora extends StatelessWidget {
  const Aurora({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final double strength = skin.dark ? 1.0 : 0.55;
    return Stack(
      children: <Widget>[
        Positioned.fill(child: ColoredBox(color: skin.bg)),
        Positioned(
          top: -240,
          left: -160,
          child: _Glow(color: skin.accent.withValues(alpha: 0.10 * strength), size: 560),
        ),
        Positioned(
          bottom: -260,
          right: -180,
          child: _Glow(color: skin.accent2.withValues(alpha: 0.10 * strength), size: 620),
        ),
        Positioned.fill(child: child),
      ],
    );
  }
}

class _Glow extends StatelessWidget {
  const _Glow({required this.color, required this.size});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: RadialGradient(
            colors: <Color>[color, color.withValues(alpha: 0)],
            stops: const <double>[0.0, 1.0],
          ),
        ),
      ),
    );
  }
}

/// The one surface primitive: gradient fill, hairline border, optional glow.
class Glass extends StatelessWidget {
  const Glass({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = 20,
    this.glow,
    this.onTap,
    this.onLongPress,
    this.borderColor,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final Color? glow;
  final VoidCallback? onTap;

  /// Long press is how a list enters selection mode without a visible checkbox
  /// taking up space on every row.
  final VoidCallback? onLongPress;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final BorderRadius shape = BorderRadius.circular(radius);
    final Widget content = Container(
      decoration: BoxDecoration(
        borderRadius: shape,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            Color.alphaBlend(skin.surface.withValues(alpha: 0.96), skin.bg),
            Color.alphaBlend(skin.surfaceAlt.withValues(alpha: 0.92), skin.bg),
          ],
        ),
        border: Border.all(color: borderColor ?? skin.line, width: 1),
        boxShadow: <BoxShadow>[
          if (glow != null)
            BoxShadow(color: glow!.withValues(alpha: 0.22), blurRadius: 32, offset: const Offset(0, 12)),
          if (skin.dark)
            const BoxShadow(color: Color(0x33000000), blurRadius: 18, offset: Offset(0, 8)),
        ],
      ),
      child: Padding(padding: padding, child: child),
    );
    if (onTap == null && onLongPress == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: shape,
        onTap: onTap,
        onLongPress: onLongPress,
        splashColor: skin.accent.withValues(alpha: 0.06),
        highlightColor: skin.accent.withValues(alpha: 0.04),
        child: content,
      ),
    );
  }
}

/// A daily spend chart with axes, a peak marker and an average line.
///
/// [SpectrumBar] answers "was there a spike"; this answers "how much, when, and is
/// that unusual for me", which is the question a spending chart exists for.
class SpendChart extends StatelessWidget {
  const SpendChart({
    super.key,
    required this.values,
    required this.labels,
    required this.skin,
    this.height = 132,
  });

  final List<double> values;

  /// One label per value; only a few are drawn so they never collide.
  final List<String> labels;
  final Skin skin;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (values.isEmpty) {
      return Semantics(
        label: 'Spending chart, no spending in this window',
        container: true,
        child: SizedBox(
          height: height,
          child: Center(
            child: Text('No spending in this window.',
                style: Typo.body(skin.textFaint, size: 11.5)),
          ),
        ),
      );
    }

    final double peak = values.reduce((double a, double b) => a > b ? a : b);
    final double total = values.fold<double>(0, (double a, double b) => a + b);
    final double average = total / values.length;
    final int peakIndex = values.indexOf(peak);

    // The chart is a CustomPaint: nothing in it is text, so a screen reader finds
    // an empty box. Say what it plots, the span it covers and the two numbers the
    // painted labels show, so the shape is not the only way to read it.
    final String spoken = <String>[
      'Spending chart',
      '${values.length} ${values.length == 1 ? 'day' : 'days'}',
      'peak ${money(peak)}',
      'average ${money(average)}',
      'total ${money(total)}',
    ].join(', ');

    return Semantics(
      label: spoken,
      container: true,
      child: SizedBox(
        height: height,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints c) {
            return CustomPaint(
              size: Size(c.maxWidth, height),
              painter: _SpendPainter(
                values: values,
                peakIndex: peakIndex,
                average: average,
                peak: peak,
                accent: skin.accent,
                accent2: skin.accent2,
                grid: skin.lineSoft,
              ),
              child: Padding(
                padding: const EdgeInsets.only(bottom: 26),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text('peak ${money(peak)}',
                          style: Typo.num(skin.textDim, size: 10.5,
                              weight: FontWeight.w600)),
                      Text('avg ${money(average)}',
                          style: Typo.body(skin.textFaint, size: 10)),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _SpendPainter extends CustomPainter {
  _SpendPainter({
    required this.values,
    required this.peakIndex,
    required this.average,
    required this.peak,
    required this.accent,
    required this.accent2,
    required this.grid,
  });

  final List<double> values;
  final int peakIndex;
  final double average;
  final double peak;
  final Color accent;
  final Color accent2;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    final double chartH = size.height - 24;
    if (chartH <= 0 || peak <= 0) return;

    // Three horizontal rules give the eye something to measure against.
    final Paint line = Paint()
      ..color = grid
      ..strokeWidth = 1;
    for (int i = 0; i <= 2; i++) {
      final double y = chartH * i / 2;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), line);
    }

    // The average, as a dashed rule: "is today normal for me".
    final double avgY = chartH - (average / peak) * chartH;
    final Paint dash = Paint()
      ..color = accent2.withValues(alpha: 0.55)
      ..strokeWidth = 1;
    for (double x = 0; x < size.width; x += 6) {
      canvas.drawLine(Offset(x, avgY), Offset(x + 3, avgY), dash);
    }

    final double step = size.width / values.length;
    final double barW = (step * 0.62).clamp(1.5, 12.0);
    for (int i = 0; i < values.length; i++) {
      final double value = values[i];
      if (value <= 0) continue;
      final double h = (value / peak) * chartH;
      final Rect rect = Rect.fromLTWH(
        i * step + (step - barW) / 2,
        chartH - h,
        barW,
        h,
      );
      final Paint paint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: <Color>[
            accent.withValues(alpha: 0.35),
            i == peakIndex ? accent2 : accent,
          ],
        ).createShader(rect);
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(barW / 2)),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SpendPainter old) =>
      old.values != values || old.accent != accent;
}

/// 1px gradient rule. Used to separate sections without a box.
class Hairline extends StatelessWidget {
  const Hairline({super.key, this.opacity = 1, this.height = 1});

  final double opacity;
  final double height;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Container(
      height: height,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[
            skin.line.withValues(alpha: 0),
            skin.line.withValues(alpha: opacity),
            skin.line.withValues(alpha: 0),
          ],
        ),
      ),
    );
  }
}

/// A category pill. The only saturated fill in the app.
class CategoryChip extends StatelessWidget {
  const CategoryChip(this.category, {super.key, this.dense = false});

  final String category;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Color color = skin.categoryColor(category);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: dense ? 7 : 9, vertical: dense ? 2 : 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: skin.dark ? 0.14 : 0.12),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: color.withValues(alpha: 0.28), width: 0.8),
      ),
      child: Text(
        categoryLabel(category),
        style: Typo.body(color, size: dense ? 10.5 : 11.5, weight: FontWeight.w600, height: 1.15),
      ),
    );
  }
}

/// Sender monogram. Colour comes from the category so the list reads as a
/// spectrum at a glance.
class SenderAvatar extends StatelessWidget {
  const SenderAvatar({
    super.key,
    required this.address,
    required this.color,
    this.size = 42,
  });

  final String address;
  final Color color;
  final double size;

  /// A phone number has no useful initials; "91" from +9198… is just noise.
  bool get _isPhone => address.replaceAll(RegExp(r'[^0-9]'), '').length >= 10;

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
    final Skin skin = SkinScope.of(context);
    final double radius = size * 0.34;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: <Color>[
            color.withValues(alpha: skin.dark ? 0.26 : 0.16),
            color.withValues(alpha: skin.dark ? 0.10 : 0.08),
          ],
        ),
        border: Border.all(color: color.withValues(alpha: 0.30), width: 0.9),
      ),
      child: _isPhone
          ? Icon(Icons.person_rounded, size: size * 0.46, color: color)
          : ExcludeSemantics(
              child: Text(
                _initials,
                style: Typo.num(color, size: size * 0.34, weight: FontWeight.w700, tracking: 0.2),
              ),
            ),
    );
  }
}

/// Filter pill used for category and range selection.
class FilterPill extends StatelessWidget {
  const FilterPill({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.color,
    this.count,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Color? color;
  final int? count;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Color tint = color ?? skin.accent;
    return Semantics(
      button: true,
      selected: selected,
      label: count == null ? label : '$label, $count messages',
      child: InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          color: selected ? tint.withValues(alpha: skin.dark ? 0.16 : 0.12) : skin.surface.withValues(alpha: 0.6),
          border: Border.all(
            color: selected ? tint.withValues(alpha: 0.55) : skin.line,
            width: 1,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              label,
              style: Typo.body(
                selected ? tint : skin.textDim,
                size: 12.5,
                weight: FontWeight.w600,
                height: 1.1,
              ),
            ),
            if (count != null && count! > 0) ...<Widget>[
              const SizedBox(width: 6),
              Text(
                countLabel(count!),
                style: Typo.num(
                  selected ? tint : skin.textFaint,
                  size: 11.5,
                  weight: FontWeight.w600,
                ),
              ),
            ],
          ],
        ),
      ),
      ),
    );
  }
}

/// Section heading with an optional action on the right.
class SectionHeader extends StatelessWidget {
  const SectionHeader({super.key, required this.title, this.trailing, this.caption});

  final String title;
  final Widget? trailing;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 2, bottom: 10, top: 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title.toUpperCase(), style: Typo.label(skin.textFaint, size: 11)),
                if (caption != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(caption!, style: Typo.body(skin.textDim, size: 12)),
                  ),
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// Small metric tile for the header strips.
class StatTile extends StatelessWidget {
  const StatTile({
    super.key,
    required this.value,
    required this.label,
    this.color,
    this.icon,
  });

  final String value;
  final String label;
  final Color? color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Color tint = color ?? skin.accent;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        if (icon != null) ...<Widget>[
          Icon(icon, size: 14, color: tint),
          const SizedBox(width: 6),
        ],
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            // Exact figures can be long ("₹19,41,46,977.43") in a tile a third of
            // a phone wide. Shrink the text to fit rather than abbreviating the
            // number: the owner wants the real figure, not "₹19.4Cr", and a
            // wrapped or clipped amount is worse than a slightly smaller one.
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(value,
                  maxLines: 1,
                  style: Typo.num(skin.text, size: 15.5, weight: FontWeight.w700)),
            ),
            Text(label, style: Typo.body(skin.textFaint, size: 10.5, height: 1.2)),
          ],
        ),
      ],
    );
  }
}

/// Circular progress used by the OTP countdown and the parcel stepper.
class RingProgress extends StatelessWidget {
  const RingProgress({
    super.key,
    required this.value,
    required this.color,
    this.size = 44,
    this.stroke = 3.5,
    this.child,
  });

  final double value;
  final Color color;
  final double size;
  final double stroke;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _RingPainter(
          value: value.clamp(0.0, 1.0),
          color: color,
          track: skin.line,
          stroke: stroke,
        ),
        child: Center(child: child),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.value,
    required this.color,
    required this.track,
    required this.stroke,
  });

  final double value;
  final Color color;
  final Color track;
  final double stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final Offset center = size.center(Offset.zero);
    final double radius = (size.shortestSide - stroke) / 2;
    final Paint base = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = track;
    canvas.drawCircle(center, radius, base);

    if (value <= 0) return;
    final Paint arc = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..shader = SweepGradient(
        startAngle: -math.pi / 2,
        endAngle: 3 * math.pi / 2,
        colors: <Color>[color.withValues(alpha: 0.35), color],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      2 * math.pi * value,
      false,
      arc,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.value != value || old.color != color || old.track != track || old.stroke != stroke;
}

/// Daily bars for the money screen. Values are already normalised by the caller.
class SpectrumBar extends StatelessWidget {
  const SpectrumBar({
    super.key,
    required this.values,
    required this.colors,
    this.height = 54,
    this.labels,
    this.highlightIndex,
  });

  final List<double> values;
  final List<Color> colors;
  final double height;
  final List<String>? labels;
  final int? highlightIndex;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    if (values.isEmpty) return SizedBox(height: height);
    final double peak = values.reduce(math.max);
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double gap = values.length > 14 ? 3 : 5;
        final double width = (constraints.maxWidth - gap * (values.length - 1)) / values.length;
        return TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: 0, end: 1),
          duration: const Duration(milliseconds: 520),
          curve: Curves.easeOutCubic,
          builder: (BuildContext context, double t, Widget? _) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                for (int i = 0; i < values.length; i++)
                  Padding(
                    padding: EdgeInsets.only(right: i == values.length - 1 ? 0 : gap),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        // A day with no spend is a gap, not a bar. A
                        // zero-height Container still paints a 1px hairline
                        // through its rounded corners, which reads as a dotted
                        // track across the chart rather than as absence.
                        if (values[i] <= 0)
                          SizedBox(width: width)
                        else
                          Container(
                            width: width,
                            // Square-root scale: on a month of card spending the
                            // biggest day can be 100x the smallest, and a linear
                            // axis flattens everything else into identical 3px
                            // dashes. The root keeps small days distinguishable
                            // while the ordering and proportions stay truthful.
                            height: math.max(
                              2,
                              height * math.sqrt(values[i] / peak) * t,
                            ),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(4),
                              gradient: LinearGradient(
                                begin: Alignment.bottomCenter,
                                end: Alignment.topCenter,
                                colors: <Color>[
                                  colors[i % colors.length].withValues(alpha: 0.35),
                                  colors[i % colors.length]
                                      .withValues(alpha: highlightIndex == i ? 1 : 0.85),
                                ],
                              ),
                            ),
                          ),
                        if (labels != null && i < labels!.length) ...<Widget>[
                          const SizedBox(height: 6),
                          Text(
                            labels![i],
                            style: Typo.body(skin.textFaint, size: 9, height: 1.1),
                            maxLines: 1,
                          ),
                        ],
                      ],
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}

/// A quiet, well-mannered empty state.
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
    final Skin skin = SkinScope.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 62,
              height: 62,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(18),
                gradient: LinearGradient(
                  colors: <Color>[
                    skin.accent.withValues(alpha: 0.16),
                    skin.accent2.withValues(alpha: 0.10),
                  ],
                ),
                border: Border.all(color: skin.line),
              ),
              child: Icon(icon, size: 27, color: skin.accent),
            ),
            const SizedBox(height: 18),
            Text(title, style: Typo.title(skin.text, size: 16), textAlign: TextAlign.center),
            const SizedBox(height: 7),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: Typo.body(skin.textDim, size: 13, height: 1.5),
              ),
            ),
            if (action != null) ...<Widget>[const SizedBox(height: 20), action!],
          ],
        ),
      ),
    );
  }
}

/// Staggered entrance for list content. One tween per child, capped delay, so a
/// long list does not spend a second sliding in.
class Stagger extends StatelessWidget {
  const Stagger({super.key, required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final int delay = math.min(index, 6) * 40;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: 1),
      duration: Duration(milliseconds: 240 + delay),
      curve: Curves.easeOutCubic,
      builder: (BuildContext context, double t, Widget? child) {
        final double eased = t.clamp(0.0, 1.0);
        return Opacity(
          opacity: eased,
          child: Transform.translate(offset: Offset(0, (1 - eased) * 10), child: child),
        );
      },
      child: child,
    );
  }
}

/// The glowing dot used for unread markers.
class GlowDot extends StatelessWidget {
  const GlowDot({super.key, required this.color, this.size = 7});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: <BoxShadow>[BoxShadow(color: color.withValues(alpha: 0.6), blurRadius: 7)],
      ),
    );
  }
}

/// Material's own theme, derived from the [Skin].
///
/// The screens do their own painting, but dialogs, date pickers, menus and text
/// fields are Material widgets with their own default colours. Rather than
/// restyle each one at every call site, the palette is pushed into the
/// [ThemeData] once so anything Material picks up by default is already right.
ThemeData themeFor(Skin skin) {
  final Brightness brightness = skin.dark ? Brightness.dark : Brightness.light;
  final ColorScheme base = ColorScheme.fromSeed(seedColor: skin.accent, brightness: brightness);
  final ColorScheme scheme = base.copyWith(
    primary: skin.accent,
    onPrimary: skin.dark ? const Color(0xFF04131A) : Colors.white,
    secondary: skin.accent2,
    surface: skin.surface,
    onSurface: skin.text,
    error: skin.danger,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: Typo.sans,
    scaffoldBackgroundColor: skin.bg,
    splashFactory: InkSparkle.splashFactory,
    textTheme: TextTheme(
      titleLarge: Typo.title(skin.text, size: 20),
      titleMedium: Typo.body(skin.text, size: 15, weight: FontWeight.w600),
      bodyMedium: Typo.body(skin.text, size: 14),
      bodySmall: Typo.body(skin.textDim, size: 12),
      labelLarge: Typo.body(skin.text, size: 13, weight: FontWeight.w600),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: skin.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: skin.line),
      ),
      titleTextStyle: Typo.title(skin.text, size: 17),
      contentTextStyle: Typo.body(skin.textDim, size: 13.5, height: 1.5),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: skin.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: skin.line),
      ),
      textStyle: Typo.body(skin.text, size: 13),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: skin.dark ? skin.surfaceAlt : const Color(0xFF111826),
      contentTextStyle: Typo.body(Colors.white, size: 13),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: skin.accent,
        foregroundColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
        textStyle: Typo.body(skin.bg, size: 13, weight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        foregroundColor: skin.accent,
        textStyle: Typo.body(skin.accent, size: 13, weight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: skin.text,
        side: BorderSide(color: skin.line),
        textStyle: Typo.body(skin.text, size: 13, weight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: skin.dark ? skin.surface : Colors.white,
      hintStyle: Typo.body(skin.textFaint, size: 13),
      labelStyle: Typo.body(skin.textDim, size: 13),
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 13),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: skin.line),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: skin.line),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: skin.accent.withValues(alpha: 0.7)),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
        if (states.contains(WidgetState.selected)) {
          return skin.dark ? const Color(0xFF04131A) : Colors.white;
        }
        return null;
      }),
      trackColor: WidgetStateProperty.resolveWith((Set<WidgetState> states) {
        if (states.contains(WidgetState.selected)) return skin.accent;
        return null;
      }),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(color: skin.accent),
    datePickerTheme: DatePickerThemeData(
      backgroundColor: skin.surfaceAlt,
      surfaceTintColor: Colors.transparent,
      headerBackgroundColor: skin.surface,
      headerForegroundColor: skin.text,
    ),
  );
}
