/// Credit card cycles: what each card is owed, when it is due, what has been paid.
///
/// This exists because a card is not a stream of transactions — it is a monthly
/// cycle with one bill and a series of repayments against it. The distinguish it
/// from the Money page matters: a ₹60,000 bill is not ₹60,000 of spending, it is
/// a debt that arrives on a date and gets paid down.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor package
// newer than this app's dependency floor; migrating is a separate change.

import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'shell.dart';

class CardsScreen extends StatefulWidget {
  const CardsScreen({super.key, required this.state});

  final AppState state;

  @override
  State<CardsScreen> createState() => _CardsScreenState();
}

class _CardsScreenState extends State<CardsScreen> {
  List<Map<String, Object?>> _cards = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store.cardCycles();
    if (!mounted) return;
    setState(() {
      _cards = rows;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: SafeArea(
        bottom: false,
        child: PageFrame(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Cards', style: Typo.title(skin.text, size: 26)),
                          const SizedBox(height: 3),
                          Text(
                            _cards.isEmpty
                                ? 'No card bills seen yet'
                                : '${_cards.length} ${_cards.length == 1 ? 'card' : 'cards'} · '
                                    'one bill per cycle, however many alerts arrive',
                            style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                          ),
                        ],
                      ),
                    ),
                    RoundButton(
                      icon: Icons.refresh_rounded,
                      tooltip: 'Refresh',
                      onPressed: _load,
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _cards.isEmpty
                        ? _EmptyState(skin: skin)
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: _cards.length,
                            separatorBuilder: (BuildContext _, int _) => const SizedBox(height: 12),
                            itemBuilder: (BuildContext context, int i) {
                              return _CardCycleTile(
                                row: _cards[i],
                                state: widget.state,
                                skin: skin,
                                onChanged: _load,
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
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.skin});
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(Icons.credit_card_rounded, size: 34, color: skin.textFaint),
            const SizedBox(height: 12),
            Text('No card bills yet', style: Typo.body(skin.text, size: 15)),
            const SizedBox(height: 6),
            Text(
              'When a card issuer announces a bill — or any merchant repeats it — '
              'the cycle appears here once, with its due date.',
              textAlign: TextAlign.center,
              style: Typo.body(skin.textFaint, size: 12, height: 1.5),
            ),
          ],
        ),
      ),
    );
  }
}

/// One card's current cycle.
class _CardCycleTile extends StatelessWidget {
  const _CardCycleTile({
    required this.row,
    required this.state,
    required this.skin,
    required this.onChanged,
  });

  final Map<String, Object?> row;
  final AppState state;
  final Skin skin;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final String issuer = '${row['issuer'] ?? ''}'.toUpperCase();
    final String? last4 = row['last4'] as String?;
    final String? label = row['label'] as String?;
    final double? due = (row['due_amount'] as num?)?.toDouble();
    final double paid = ((row['paid'] as num?) ?? 0).toDouble();
    final int? dueAt = (row['due_at'] as num?)?.toInt();
    final double outstanding = ((due ?? 0) - paid).clamp(0, double.infinity);
    final int now = DateTime.now().millisecondsSinceEpoch;

    // When no bill is outstanding, project the next one from the learned day.
    final int? cycleDay = (row['cycle_day'] as num?)?.toInt();
    String? projection;
    if (dueAt == null && cycleDay != null) {
      final DateTime today = DateTime.fromMillisecondsSinceEpoch(now);
      DateTime next = DateTime(today.year, today.month, cycleDay, 12);
      if (next.isBefore(today)) {
        next = DateTime(today.year, today.month + 1, cycleDay, 12);
      }
      projection = next.day.toString();
    }

    final bool overdue = dueAt != null && dueAt < now && outstanding > 0;
    final bool dueSoon = dueAt != null &&
        !overdue &&
        outstanding > 0 &&
        dueAt - now < 5 * 86400000;

    final Color accent = overdue
        ? skin.danger
        : (dueSoon ? skin.warning : skin.accent);

    return Glass(
      padding: const EdgeInsets.all(16),
      glow: outstanding > 0 ? accent : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.credit_card_rounded, size: 17, color: accent),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '$issuer${last4 == null ? '' : ' $last4'}',
                      style: Typo.body(skin.text, size: 14.5, weight: FontWeight.w600),
                    ),
                    // Only when it says something the issuer does not.
                    if (label != null && label.toLowerCase() != issuer.toLowerCase())
                      Text(label, style: Typo.body(skin.textFaint, size: 11)),
                  ],
                ),
              ),
              if (due != null)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: <Widget>[
                    Text(
                      money(outstanding),
                      style: Typo.num(accent, size: 18, weight: FontWeight.w700),
                    ),
                    Text(
                      outstanding > 0 ? 'outstanding' : 'settled',
                      style: Typo.body(skin.textFaint, size: 9.5),
                    ),
                  ],
                ),
            ],
          ),
          if (due == null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              projection == null
                  ? 'No bill announced for this card yet.'
                  : 'Bills on the $projection of each month; nothing outstanding '
                      'right now.',
              style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
            ),
          ] else ...<Widget>[
            const SizedBox(height: 12),
            // How much of the bill is gone, as a bar.
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: due <= 0 ? 0 : (paid / due).clamp(0, 1),
                minHeight: 6,
                backgroundColor: skin.lineSoft,
                valueColor: AlwaysStoppedAnimation<Color>(
                  paid >= due ? skin.positive : accent,
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                _Meta(
                  label: 'bill',
                  value: money(due),
                  skin: skin,
                ),
                const SizedBox(width: 16),
                _Meta(
                  label: 'repaid',
                  value: money(paid),
                  skin: skin,
                  colour: skin.positive,
                ),
                const Spacer(),
                if (dueAt != null)
                  _Meta(
                    label: overdue ? 'was due' : 'due',
                    value: absoluteTime(dueAt).split(',').first,
                    skin: skin,
                    colour: accent,
                  ),
              ],
            ),
            if (overdue) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                'Past its due date and still unpaid.',
                style: Typo.body(skin.danger, size: 11),
              ),
            ],
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => CardDetailScreen(
                        state: state,
                        row: row,
                      ),
                    ),
                  );
                  await onChanged();
                },
                icon: const Icon(Icons.receipt_long_rounded, size: 15),
                label: const Text('Payments'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _Meta extends StatelessWidget {
  const _Meta({
    required this.label,
    required this.value,
    required this.skin,
    this.colour,
  });

  final String label;
  final String value;
  final Skin skin;
  final Color? colour;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(label, style: Typo.body(skin.textFaint, size: 9.5)),
        Text(value,
            style: Typo.num(colour ?? skin.textDim, size: 12.5, weight: FontWeight.w600)),
      ],
    );
  }
}

/// Every repayment recorded against one cycle.
class CardDetailScreen extends StatefulWidget {
  const CardDetailScreen({super.key, required this.state, required this.row});

  final AppState state;
  final Map<String, Object?> row;

  @override
  State<CardDetailScreen> createState() => _CardDetailScreenState();
}

class _CardDetailScreenState extends State<CardDetailScreen> {
  List<Map<String, Object?>> _payments = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final int cardId = (widget.row['id']! as num).toInt();
    final String cycle = '${widget.row['cycle_key'] ?? ''}';
    final List<Map<String, Object?>> rows =
        await widget.state.store.cardPaymentsFor(cardId, cycle);
    if (!mounted) return;
    setState(() {
      _payments = rows;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Map<String, Object?> r = widget.row;
    final String issuer = '${r['issuer'] ?? ''}'.toUpperCase();
    final String? last4 = r['last4'] as String?;
    final double due = ((r['due_amount'] as num?) ?? 0).toDouble();
    final double paid = ((r['paid'] as num?) ?? 0).toDouble();
    final int? dueAt = (r['due_at'] as num?)?.toInt();
    final double outstanding = (due - paid).clamp(0, double.infinity);

    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 16, 6),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '$issuer${last4 == null ? '' : ' $last4'}',
                        style: Typo.title(skin.text, size: 17),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                  children: <Widget>[
                    Glass(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('OUTSTANDING',
                              style: Typo.label(skin.textFaint)),
                          const SizedBox(height: 3),
                          Text(
                            money(outstanding),
                            style: Typo.hero(
                              outstanding > 0 ? skin.text : skin.positive,
                              size: 32,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            'Bill ${money(due)} · repaid ${money(paid)}'
                            '${dueAt == null ? '' : ' · ${absoluteTime(dueAt).split(',').first}'}',
                            style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    SectionHeader(
                      title: 'Repayments',
                      caption: _payments.isEmpty
                          ? 'None recorded for this cycle.'
                          : '${_payments.length} recorded, each counted once.',
                    ),
                    if (_loading)
                      const Center(
                        child: Padding(
                          padding: EdgeInsets.all(20),
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    else if (_payments.isEmpty)
                      Glass(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          'A repayment shows here when the card issuer confirms it, '
                          'or when your bank reports the debit. Both messages are the '
                          'same payment and are recorded once.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.5),
                        ),
                      )
                    else
                      Glass(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          children: <Widget>[
                            for (final Map<String, Object?> p in _payments)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 9),
                                child: Row(
                                  children: <Widget>[
                                    Icon(Icons.south_west_rounded,
                                        size: 14, color: skin.positive),
                                    const SizedBox(width: 9),
                                    Expanded(
                                      child: Text(
                                        (p['source'] as String?) == 'bank'
                                            ? 'Bank debit'
                                            : 'Card credit',
                                        style: Typo.body(skin.text, size: 12.5),
                                      ),
                                    ),
                                    Column(
                                      crossAxisAlignment: CrossAxisAlignment.end,
                                      children: <Widget>[
                                        Text(
                                          money((p['amount'] as num).toDouble()),
                                          style: Typo.num(skin.text, size: 13,
                                              weight: FontWeight.w600),
                                        ),
                                        Text(
                                          dayLabel(
                                              ((p['paid_at'] as num?) ?? 0).toInt()),
                                          style: Typo.body(skin.textFaint, size: 9.5),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                          ],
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
}
