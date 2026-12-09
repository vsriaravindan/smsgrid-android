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
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final AppState state = widget.state;
    final DateTime now = DateTime.now();
    final int since = now
        .subtract(const Duration(days: 90))
        .millisecondsSinceEpoch;
    final List<Map<String, Object?>> rows =
        await state.store.spendByDay(sinceMs: since);
    if (!mounted) return;
    setState(() {
      // Newest first is what you want when scanning for a bad day.
      _days = rows.reversed.toList();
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
                child: Text(
                  'Last 90 days. Tap a day for the transactions behind it.',
                  style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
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
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                            itemCount: _days.length,
                            separatorBuilder: (BuildContext _, int _) =>
                                const SizedBox(height: 8),
                            itemBuilder: (BuildContext context, int i) {
                              final Map<String, Object?> d = _days[i];
                              final int day = ((d['day'] as num?) ?? 0).toInt();
                              final double amount =
                                  ((d['amount'] as num?) ?? 0).toDouble();
                              final int count = ((d['count'] as num?) ?? 0).toInt();
                              return Glass(
                                padding: EdgeInsets.zero,
                                child: InkWell(
                                  borderRadius: BorderRadius.circular(16),
                                  onTap: () => _openDay(context, day, amount, count),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 14, vertical: 12),
                                    child: Row(
                                      children: <Widget>[
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: <Widget>[
                                              Text(dayLabel(day),
                                                  style: Typo.body(skin.text,
                                                      size: 13,
                                                      weight: FontWeight.w500)),
                                              Text(
                                                '$count ${count == 1 ? 'payment' : 'payments'}',
                                                style: Typo.body(skin.textFaint,
                                                    size: 10.5),
                                              ),
                                            ],
                                          ),
                                        ),
                                        Text(money(amount),
                                            style: Typo.num(skin.text, size: 13.5,
                                                weight: FontWeight.w600)),
                                        const SizedBox(width: 6),
                                        Icon(Icons.chevron_right_rounded,
                                            size: 16, color: skin.textFaint),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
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
}
