/// Spending, day by day, and then transaction by transaction.
///
/// The bar chart answers "how much" and stops there. This is the answer to "which
/// day, and what was it" — the question you actually ask when a total looks wrong.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'money_detail_screen.dart';
import 'shell.dart';

class DailySpendScreen extends StatefulWidget {
  const DailySpendScreen({super.key, required this.state});

  final AppState state;

  @override
  State<DailySpendScreen> createState() => _DailySpendScreenState();
}

class _DailySpendScreenState extends State<DailySpendScreen> {
  List<Map<String, Object?>> _days = <Map<String, Object?>>[];
  List<double> _series = <double>[];
  List<String> _labels = <String>[];
  bool _loading = true;
  bool _yearly = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final AppState state = widget.state;
    final DateTime now = DateTime.now();
    List<Map<String, Object?>> rows;
    List<double> series;
    List<String> labels;
    if (_yearly) {
      final DateTime jan1 = DateTime(now.year, 1, 1);
      final List<Map<String, Object?>> months =
          await state.store.spendByMonth(sinceMs: jan1.millisecondsSinceEpoch);
      final Map<int, Map<String, Object?>> byMonth = <int, Map<String, Object?>>{
        for (final Map<String, Object?> m in months)
          ((m['day'] as num?) ?? 0).toInt(): m,
      };
      rows = months;
      series = <double>[];
      labels = <String>[];
      const List<String> names = <String>[
        'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
        'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
      ];
      for (int i = 0; i < 12; i++) {
        final int key = DateTime(now.year, i + 1, 1).millisecondsSinceEpoch;
        series.add(((byMonth[key]?['amount'] as num?) ?? 0).toDouble());
        labels.add(names[i]);
      }
    } else {
      final int since = now
          .subtract(const Duration(days: 90))
          .millisecondsSinceEpoch;
      rows = await state.store.spendByDay(sinceMs: since);
      // A dense series with the quiet days kept as zeroes: a chart that skips them
      // makes two separate weeks of spending look like one continuous habit.
      const int span = 90;
      const int dayMs = 86400000;
      final int today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
      final Map<int, double> byDay = <int, double>{
        for (final Map<String, Object?> row in rows)
          ((row['day'] as num?) ?? 0).toInt(): ((row['amount'] as num?) ?? 0).toDouble(),
      };
      series = <double>[
        for (int i = span - 1; i >= 0; i--) byDay[today - i * dayMs] ?? 0,
      ];
      labels = <String>[
        for (int i = span - 1; i >= 0; i--) dayLabel(today - i * dayMs),
      ];
    }
    if (!mounted) return;
    setState(() {
      // Newest first is what you want when scanning for a bad day.
      _days = rows.reversed.toList();
      _series = series;
      _labels = labels;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 16, 4),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('Daily spend',
                          style: Typo.title(skin.text, size: 17)),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Wrap(
                      spacing: 8,
                      children: <Widget>[
                        ChoiceChip(
                          label: const Text('Last 90 days'),
                          selected: !_yearly,
                          onSelected: (_) {
                            if (_yearly) {
                              setState(() => _yearly = false);
                              _load();
                            }
                          },
                        ),
                        ChoiceChip(
                          label: Text('This year (${DateTime.now().year})'),
                          selected: _yearly,
                          onSelected: (_) {
                            if (!_yearly) {
                              setState(() => _yearly = true);
                              _load();
                            }
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _yearly
                          ? 'Month by month this year. Tap a month for the payments inside it.'
                          : 'Last 90 days. Tap a day for the transactions behind it.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _days.isEmpty
                        ? Center(
                            child: Text('No spending recorded in this window.',
                                style: Typo.body(skin.textFaint, size: 12.5)),
                          )
                        : ListView(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                            children: <Widget>[
                              // The detailed chart comes first, above the history
                              // it summarises: a list of days tells you what
                              // happened, a chart tells you whether it is unusual.
                              _SpendSummary(
                                series: _series,
                                labels: _labels,
                                days: _days,
                                skin: skin,
                                hidden: widget.state.numbersHidden,
                                periodLabel: _yearly ? 'THIS YEAR' : 'LAST 90 DAYS',
                              ),
                              const SizedBox(height: 18),
                              SectionHeader(
                                title: _yearly ? 'Month by month' : 'Day by day',
                                caption: _yearly
                                    ? 'Newest first. Tap a month for its payments.'
                                    : 'Newest first. Tap a day for the payments.',
                              ),
                              for (final Map<String, Object?> d in _days)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: _DayTile(
                                    row: d,
                                    skin: skin,
                                    onTap: () => _yearly
                                        ? _openMonth(
                                            context,
                                            ((d['day'] as num?) ?? 0).toInt(),
                                            ((d['amount'] as num?) ?? 0).toDouble(),
                                            ((d['count'] as num?) ?? 0).toInt(),
                                          )
                                        : _openDay(
                                            context,
                                            ((d['day'] as num?) ?? 0).toInt(),
                                            ((d['amount'] as num?) ?? 0).toDouble(),
                                            ((d['count'] as num?) ?? 0).toInt(),
                                          ),
                                  ),
                                ),
                            ],
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openDay(
    BuildContext context,
    int dayStart,
    double amount,
    int count,
  ) async {
    final AppState state = widget.state;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: state,
          title: dayLabel(dayStart),
          caption: '$count ${count == 1 ? 'payment' : 'payments'} · ${money(amount)}',
          loader: () => state.store.spendOnDay(
            dayStartMs: dayStart,
            dayEndMs: dayStart + 86400000,
          ),
        ),
      ),
    );
  }

  Future<void> _openMonth(
    BuildContext context,
    int monthStart,
    double amount,
    int count,
  ) async {
    final AppState state = widget.state;
    final DateTime d = DateTime.fromMillisecondsSinceEpoch(monthStart);
    final int end = DateTime(d.year, d.month + 1, 1).millisecondsSinceEpoch;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: state,
          title: '${_monthName(d.month)} ${d.year}',
          caption: '$count ${count == 1 ? 'payment' : 'payments'} · ${money(amount)}',
          loader: () => state.store.spendBetween(startMs: monthStart, endMs: end),
        ),
      ),
    );
  }
}

String _monthName(int m) => const <String>[
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ][m - 1];

/// The chart and the four numbers that make it readable.
///
/// A sparkline alone answers "roughly how much"; the peak day, the average and the
/// busiest day answer "is that normal for me", which is the question behind
/// tapping the small chart on Money in the first place.
class _SpendSummary extends StatelessWidget {
  const _SpendSummary({
    required this.series,
    required this.labels,
    required this.days,
    required this.skin,
    required this.hidden,
    this.periodLabel = 'LAST 90 DAYS',
  });

  final List<double> series;
  final List<String> labels;
  final List<Map<String, Object?>> days;
  final Skin skin;
  final bool hidden;
  final String periodLabel;

  @override
  Widget build(BuildContext context) {
    final double total =
        series.fold<double>(0, (double a, double b) => a + b);
    final int activeDays = series.where((double v) => v > 0).length;
    final double averageOnActive =
        activeDays == 0 ? 0 : total / activeDays;

    double peak = 0;
    int peakIndex = 0;
    int busiestCount = 0;
    for (int i = 0; i < series.length; i++) {
      if (series[i] > peak) {
        peak = series[i];
        peakIndex = i;
      }
    }
    for (final Map<String, Object?> d in days) {
      final int count = ((d['count'] as num?) ?? 0).toInt();
      if (count > busiestCount) busiestCount = count;
    }
    final String peakDay =
        labels.isEmpty ? '—' : labels[peakIndex.clamp(0, labels.length - 1)];
    final String mask = hidden ? kHiddenMoney : '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Glass(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
          glow: skin.accent,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('SPENT · $periodLabel', style: Typo.label(skin.textFaint)),
              const SizedBox(height: 4),
              Text(hidden ? kHiddenMoney : money(total),
                  style: Typo.hero(skin.text, size: 30)),
              const SizedBox(height: 14),
              SpendChart(
                values: series,
                labels: labels,
                skin: skin,
                height: 190,
              ),
              const SizedBox(height: 14),
              // Three figures across a phone: compact money and a scaling value
              // text, because "₹1,23,456" in a 110 px column overflows.
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: _MiniStat(
                      value: hidden ? mask : _compact(averageOnActive),
                      label: periodLabel == 'THIS YEAR' ? 'avg spend month' : 'avg spend day',
                      color: skin.accent,
                      icon: Icons.show_chart_rounded,
                    ),
                  ),
                  Expanded(
                    child: _MiniStat(
                      value: hidden ? mask : _compact(peak),
                      label: 'peak · $peakDay',
                      color: skin.warning,
                      icon: Icons.bolt_rounded,
                    ),
                  ),
                  Expanded(
                    child: _MiniStat(
                      value: '$activeDays',
                      label: periodLabel == 'THIS YEAR' ? 'months with spend' : 'days with spend',
                      color: skin.accent2,
                      icon: Icons.calendar_today_rounded,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The exact rupee figure, always — the same rule the Money tiles use, because a
/// chart summary tile is the same width budget and the owner asked for no
/// `₹1L`-style shorthand anywhere. The tile shrinks its text to fit instead.
String _compact(num value) => money(value);

/// A figure, its label and an icon, sized to survive a third of a phone width.
class _MiniStat extends StatelessWidget {
  const _MiniStat({
    required this.value,
    required this.label,
    required this.color,
    required this.icon,
  });

  final String value;
  final String label;
  final Color color;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Icon(icon, size: 13, color: color),
        const SizedBox(height: 3),
        FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Text(value,
              style: Typo.num(skin.text, size: 14.5, weight: FontWeight.w700)),
        ),
        Text(label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Typo.body(skin.textFaint, size: 9.5, height: 1.2)),
      ],
    );
  }
}

/// One day in the history list below the chart.
class _DayTile extends StatelessWidget {
  const _DayTile({required this.row, required this.skin, required this.onTap});

  final Map<String, Object?> row;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final int day = ((row['day'] as num?) ?? 0).toInt();
    final double amount = ((row['amount'] as num?) ?? 0).toDouble();
    final int count = ((row['count'] as num?) ?? 0).toInt();
    return Glass(
      padding: EdgeInsets.zero,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(dayLabel(day),
                        style: Typo.body(skin.text, size: 13,
                            weight: FontWeight.w500)),
                    Text('$count ${count == 1 ? 'payment' : 'payments'}',
                        style: Typo.body(skin.textFaint, size: 10.5)),
                  ],
                ),
              ),
              Text(money(amount),
                  style: Typo.num(skin.text, size: 13.5, weight: FontWeight.w600)),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right_rounded, size: 16, color: skin.textFaint),
            ],
          ),
        ),
      ),
    );
  }
}
