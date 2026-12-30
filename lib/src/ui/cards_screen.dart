/// Credit card cycles: what each card is owed, when it is due, what has been paid.
///
/// This exists because a card is not a stream of transactions — it is a monthly
/// cycle with one bill and a series of repayments against it. The distinction
/// from the Money page matters: a ₹60,000 bill is not ₹60,000 of spending, it is
/// a debt that arrives on a date and gets paid down.
///
/// The list answers one question, "what do I owe right now"; the detail page
/// answers "why". Keeping both on one screen was how a settled bill from last
/// month kept looking like this month's debt.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor package
// newer than this app's dependency floor; migrating is a separate change.

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/cards.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart';
import 'shell.dart';

// ---------------------------------------------------------------------------
// The pure decisions behind the list and the detail page
// ---------------------------------------------------------------------------

/// What a card says when its settled bill is behind it and the next one has not
/// been announced. One constant so the list and the detail page cannot drift.
const String kAwaitsNextCycle = 'New cycle — statement awaited';

/// What the Cards list says about repayments no tile above it can carry.
///
/// A repayment lands on a card *row*, and a row with no number is not drawn as a
/// card (see `cardCycles`). That leaves money in the database that no tile shows, and
/// a screen which omits money does not read as incomplete — it reads as **owing
/// more than you do**. The owner's backup had 174 such repayments worth ₹1,48,861.88.
///
/// One sentence for the whole list rather than a number on each tile: `rbl` has
/// repayments and no drawn card at all, so a per-tile line would drop exactly the case
/// it was added for. The figure and the count both come from the store, which counts
/// the same live, cash-owning rows the tiles do, so the two cannot drift.
String unattributedPaymentsLine(int count, double total, {bool hidden = false}) {
  final String amount = moneyMaybe(total, hidden: hidden);
  final String noun = count == 1 ? 'repayment' : 'repayments';
  return '$count $noun worth $amount could not be matched to a card: the message '
      'that announced it named no card number, and more than one card at that bank '
      'fits. They are recorded and open from the statements below.';
}

/// The card's full name: "ICICI · 5005 · Amazon Pay".
///
/// The issuer alone is not enough once someone holds two cards from the same
/// bank, and the product name is the part people actually recognise. A label
/// that merely repeats the issuer is dropped rather than printed twice.
String cardName(Map<String, Object?> row) {
  final String issuer = '${row['issuer'] ?? ''}'.toUpperCase();
  final String? last4 = row['last4'] as String?;
  final String? label = row['label'] as String?;
  final List<String> parts = <String>[
    if (issuer.isNotEmpty) issuer,
    if (last4 != null && last4.isNotEmpty) last4,
    if (label != null &&
        label.isNotEmpty &&
        label.toLowerCase() != issuer.toLowerCase())
      label,
  ];
  return parts.isEmpty ? 'Card' : parts.join(' · ');
}

/// Whether the row carries a statement at all.
///
/// `cardCycles()` left-joins the newest bill, so a card with no messages yet has
/// a null `due_amount`. That is not a zero bill, and it must not be reported as
/// one: "₹0 outstanding" on a card nobody has billed says something untrue.
bool cardHasBill(Map<String, Object?> row) => row['due_amount'] != null;

/// True when the row's bill and its payments cannot be the same card's.
///
/// `cardCycles` flags it when `due − paid` goes below zero, which only happens
/// when a numberless alert's bill and another card's payments landed on one row.
/// −₹64,843.22 was printed as a debt; the honest answer is that the number is not
/// known, so the row must not lead with a figure at all.
bool cardIsUnaccounted(Map<String, Object?> row) =>
    ((row['unaccounted'] as num?) ?? 0) != 0;

/// What is left on the current bill, floored at zero.
///
/// The SQL already computes this as `outstanding`; the arithmetic fallback keeps
/// the helpers usable in a widget test that builds a row by hand.
double outstandingOf(Map<String, Object?> row) {
  final num? stored = row['outstanding'] as num?;
  if (stored != null) return stored.toDouble() < 0 ? 0 : stored.toDouble();
  final double due = ((row['due_amount'] as num?) ?? 0).toDouble();
  final double paid = ((row['paid'] as num?) ?? 0).toDouble();
  final double left = due - paid;
  return left < 0 ? 0 : left;
}

/// True when a statement exists and nothing is left on it.
bool isSettledRow(Map<String, Object?> row) {
  if (!cardHasBill(row)) return false;
  return outstandingOf(row) <= 0.005;
}

/// True when this card is between statements: the old bill is paid and its due
/// date is comfortably past, so the next statement has not been announced yet.
bool cardAwaitsNextCycle(Map<String, Object?> row, int nowMs) {
  if (!cardHasBill(row)) return false;
  return billAwaitsNextCycle(
    cycleKey: '${row['cycle_key'] ?? ''}',
    dueAt: (row['due_at'] as num?)?.toInt(),
    outstanding: outstandingOf(row),
    nowMs: nowMs,
  );
}

/// The one figure a card row leads with, or the reason it has none.
///
/// A settled bill is still history, not a debt. Once its cycle has rolled over
/// the honest headline is "New cycle — statement awaited", not last month's
/// amount — otherwise every card reads as overdue forever.
String cardHeadline(
  Map<String, Object?> row,
  int nowMs, {
  bool hidden = false,
}) {
  if (!cardHasBill(row)) return 'No bill yet';
  if (cardAwaitsNextCycle(row, nowMs)) return kAwaitsNextCycle;
  final double outstanding = outstandingOf(row);
  if (outstanding > 0.005) {
    return '${moneyMaybe(outstanding, hidden: hidden)} due';
  }
  return 'Bill settled';
}

/// A due date as a person says it: "in 3 days", "due today", "5 days ago".
///
/// Calendar days, not 24-hour spans: a bill due at noon tomorrow is "tomorrow"
/// at 9pm tonight even though it is only fifteen hours away.
String dueLabel(int? dueAt, int nowMs) {
  if (dueAt == null) return 'no due date';
  final DateTime due = DateTime.fromMillisecondsSinceEpoch(dueAt);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  // UTC dates so a daylight-saving shift cannot turn one day into zero or two.
  final int days = DateTime.utc(
    due.year,
    due.month,
    due.day,
  ).difference(DateTime.utc(now.year, now.month, now.day)).inDays;
  if (days == 0) return 'due today';
  if (days == 1) return 'due tomorrow';
  if (days > 1) return 'in $days days';
  if (days == -1) return '1 day ago';
  return '${-days} days ago';
}

/// "5th", "2nd", "23rd" — the way a billing day is spoken.
String ordinalDay(int day) {
  if (day >= 11 && day <= 13) return '${day}th';
  return switch (day % 10) {
    1 => '${day}st',
    2 => '${day}nd',
    3 => '${day}rd',
    _ => '${day}th',
  };
}

/// The next expected statement, from the learned billing day.
///
/// Empty when the app has never learned a day: guessing one would be worse than
/// staying quiet.
String nextStatementLabel(int? cycleDay) =>
    cycleDay == null ? '' : 'Next statement around the ${ordinalDay(cycleDay)}';

/// A cycle key ("2026-06") as a month heading ("Jun 2026").
String cycleLabel(String? cycleKey) {
  final RegExpMatch? match = RegExp(r'^(\d{4})-(\d{2})$')
      .firstMatch(cycleKey ?? '');
  if (match == null) {
    return cycleKey == null || cycleKey.isEmpty ? 'statement' : cycleKey;
  }
  final int month = int.tryParse(match.group(2)!) ?? 0;
  if (month < 1 || month > 12) return cycleKey!;
  const List<String> names = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return '${names[month - 1]} ${match.group(1)}';
}

/// One cycle's repayments, summed.
double paymentsTotal(List<Map<String, Object?>> rows) => rows.fold<double>(
  0,
  (double sum, Map<String, Object?> row) =>
      sum + ((row['amount'] as num?) ?? 0).toDouble(),
);

/// The source SMS behind a bill or repayment row, or null if it is gone.
///
/// The list screens batch-load their messages, so this asks `Store` for the one
/// row. A hidden or blocked message stays gone: opening it twice would undo the
/// owner's delete, and a blocked sender's money is already out of every total, so
/// its message must not open from a row either.
Future<Map<String, Object?>?> sourceMessageFor(
  AppState state,
  int messageId,
) =>
    state.store.liveMessage(messageId);

// ---------------------------------------------------------------------------
// The list
// ---------------------------------------------------------------------------

class CardsScreen extends StatefulWidget {
  const CardsScreen({super.key, required this.state});

  final AppState state;

  @override
  State<CardsScreen> createState() => _CardsScreenState();
}

class _CardsScreenState extends State<CardsScreen> {
  List<Map<String, Object?>> _cards = <Map<String, Object?>>[];
  ({int count, double total})? _unattributed;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store
        .cardCycles();
    final ({int count, double total})? unmatched =
        await widget.state.store.unattributedPayments();
    if (!mounted) return;
    setState(() {
      _cards = rows;
      _unattributed = unmatched;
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
                                      'one bill per cycle · tap a card for its history',
                            style: Typo.body(
                              skin.textFaint,
                              size: 11.5,
                              height: 1.4,
                            ),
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
                    ? const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : _cards.isEmpty
                    ? _EmptyState(skin: skin)
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                        // One extra entry for the unmatched-repayment statement, so it
                        // sits under the last tile rather than over the first — it is a
                        // footnote about money the tiles above it cannot carry, not a
                        // card.
                        itemCount: _cards.length + (_unattributed == null ? 0 : 1),
                        separatorBuilder: (BuildContext _, int _) =>
                            const SizedBox(height: 12),
                        itemBuilder: (BuildContext context, int i) {
                          if (i == _cards.length) {
                            final ({int count, double total}) u = _unattributed!;
                            return Padding(
                              padding: const EdgeInsets.fromLTRB(2, 6, 2, 0),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(10),
                                onTap: () async {
                                  await Navigator.of(context).push(
                                    MaterialPageRoute<void>(
                                      builder: (BuildContext _) =>
                                          UnattributedPaymentsScreen(
                                        state: widget.state,
                                      ),
                                    ),
                                  );
                                  await _load();
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      vertical: 6, horizontal: 2),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Expanded(
                                        child: Text(
                                          unattributedPaymentsLine(
                                            u.count,
                                            u.total,
                                            hidden: widget.state.numbersHidden,
                                          ),
                                          style: Typo.body(
                                            skin.textFaint,
                                            size: 11.5,
                                            height: 1.45,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Icon(Icons.chevron_right_rounded,
                                          size: 16, color: skin.textFaint),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          }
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
///
/// The whole tile is the tap target: a card is a place, not a line item, and a
/// tiny "Payments" link made the history look like an afterthought. The chevron
/// is the same one every drill-down row in the app uses.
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

  Future<void> _open(BuildContext context) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => CardDetailScreen(state: state, row: row),
      ),
    );
    await onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final bool hasBill = cardHasBill(row);
    final bool awaits = cardAwaitsNextCycle(row, now);
    final bool settled = isSettledRow(row);
    final double due = ((row['due_amount'] as num?) ?? 0).toDouble();
    final double paid = ((row['paid'] as num?) ?? 0).toDouble();
    final double outstanding = outstandingOf(row);
    final int? dueAt = (row['due_at'] as num?)?.toInt();
    final int? cycleDay = (row['cycle_day'] as num?)?.toInt();
    final String headline = cardHeadline(row, now, hidden: state.numbersHidden);

    final bool overdue =
        hasBill && dueAt != null && dueAt < now && outstanding > 0.005;
    final bool dueSoon =
        hasBill &&
        !overdue &&
        outstanding > 0.005 &&
        dueAt != null &&
        dueAt - now < 5 * 86400000;

    // Settled and between statements are calm states; only real debt gets heat.
    final Color accent = overdue
        ? skin.danger
        : (dueSoon
              ? skin.warning
              : (awaits || settled ? skin.positive : skin.accent));

    final String expected = nextStatementLabel(cycleDay);

    return Glass(
      padding: const EdgeInsets.all(16),
      glow: outstanding > 0.005 ? accent : null,
      onTap: () => _open(context),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.credit_card_rounded, size: 17, color: accent),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  cardName(row),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(
                    skin.text,
                    size: 14.5,
                    weight: FontWeight.w600,
                  ),
                ),
              ),
              // Between statements the sentence gets a line of its own; a figure
              // would have nothing to say.
              if (!awaits) ...<Widget>[
                const SizedBox(width: 10),
                Text(
                  headline,
                  style: Typo.num(accent, size: 16, weight: FontWeight.w700),
                ),
              ],
              const SizedBox(width: 4),
              Icon(
                Icons.chevron_right_rounded,
                size: 17,
                color: skin.textFaint,
              ),
            ],
          ),
          if (awaits) ...<Widget>[
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Icon(Icons.autorenew_rounded, size: 14, color: skin.positive),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    headline,
                    style: Typo.body(
                      skin.positive,
                      size: 12.5,
                      weight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 2),
            Padding(
              padding: const EdgeInsets.only(left: 21),
              child: Text(
                expected.isEmpty
                    ? 'The last statement is settled; the next one has not '
                          'arrived yet.'
                    : '$expected. The last statement is settled.',
                style: Typo.body(skin.textFaint, size: 10.5, height: 1.4),
              ),
            ),
          ] else if (!hasBill) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              cycleDay == null
                  ? 'No statement announced for this card yet.'
                  : 'No statement announced yet. Statements tend to arrive '
                        'around the ${ordinalDay(cycleDay)}.',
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
                  value: moneyMaybe(due, hidden: state.numbersHidden),
                  skin: skin,
                ),
                const SizedBox(width: 16),
                _Meta(
                  label: 'repaid',
                  value: moneyMaybe(paid, hidden: state.numbersHidden),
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
        Text(
          value,
          style: Typo.num(
            colour ?? skin.textDim,
            size: 12.5,
            weight: FontWeight.w600,
          ),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Detail
// ---------------------------------------------------------------------------

/// One card's current cycle, its repayments, and every statement before it.
///
/// This is where "the old bill still exists" lives. The list must not present a
/// settled cycle as a debt, but the owner still needs to be able to check what
/// the statement said and which SMS announced it.
class CardDetailScreen extends StatefulWidget {
  const CardDetailScreen({super.key, required this.state, required this.row});

  final AppState state;
  final Map<String, Object?> row;

  @override
  State<CardDetailScreen> createState() => _CardDetailScreenState();
}

class _CardDetailScreenState extends State<CardDetailScreen> {
  late Map<String, Object?> _row = Map<String, Object?>.from(widget.row);
  List<Map<String, Object?>> _payments = <Map<String, Object?>>[];
  List<Map<String, Object?>> _bills = <Map<String, Object?>>[];
  final Map<String, double> _paidByCycle = <String, double>{};
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final int cardId = (widget.row['id']! as num).toInt();
    final String cycle = '${widget.row['cycle_key'] ?? ''}';
    final List<Map<String, Object?>> bills = await widget.state.store
        .cardBillHistory(cardId);
    final List<Map<String, Object?>> payments = await widget.state.store
        .cardPaymentsFor(cardId, cycle);

    // The current cycle's repayments are already loaded; older cycles are read
    // one by one so history can mark each statement settled honestly. There are
    // a handful of months per card, not thousands of rows.
    final Map<String, double> paidByCycle = <String, double>{};
    for (final Map<String, Object?> bill in bills) {
      final String key = '${bill['cycle_key'] ?? ''}';
      paidByCycle[key] = key == cycle
          ? paymentsTotal(payments)
          : paymentsTotal(
              await widget.state.store.cardPaymentsFor(cardId, key),
            );
    }

    if (!mounted) return;
    final double due = ((_row['due_amount'] as num?) ?? 0).toDouble();
    final double paidNow = paidByCycle[cycle] ?? paymentsTotal(payments);
    final Map<String, Object?> updated = Map<String, Object?>.from(_row)
      ..['paid'] = paidNow
      ..['outstanding'] = due - paidNow;
    setState(() {
      _row = updated;
      _bills = bills;
      _payments = payments;
      _paidByCycle
        ..clear()
        ..addAll(paidByCycle);
      _loading = false;
    });
  }

  Future<void> _markSettled() async {
    final int cardId = (widget.row['id']! as num).toInt();
    final String cycle = '${widget.row['cycle_key'] ?? ''}';
    final double outstanding = outstandingOf(_row);
    if (cycle.isEmpty || outstanding <= 0.005) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Mark this statement settled?'),
        content: Text(
          'This records a payment of ${money(outstanding)} by hand for $cycle, '
          'with no SMS behind it. It counts once in every total and stays '
          'traceable as a manual entry.',
        ),
        actions: <Widget>[
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Mark settled')),
        ],
      ),
    );
    if (ok != true) return;
    final double? recorded =
        await widget.state.store.settleCardCycle(cardId, cycle);
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          recorded == null
              ? 'That statement was already settled.'
              : 'Recorded ${money(recorded)} paid by hand',
        ),
      ),
    );
  }

  Future<void> _openMessage(int? messageId) async {
    if (messageId == null) return;
    final Map<String, Object?>? message = await sourceMessageFor(
      widget.state,
      messageId,
    );
    if (!mounted) return;
    if (message == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That message is no longer in SMSGrid.')),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            MessageDetailScreen(state: widget.state, message: message),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Map<String, Object?> r = _row;
    final int now = DateTime.now().millisecondsSinceEpoch;
    final bool hasBill = cardHasBill(r);
    final bool awaits = cardAwaitsNextCycle(r, now);
    final bool settled = isSettledRow(r);
    final double due = ((r['due_amount'] as num?) ?? 0).toDouble();
    final double paid = ((r['paid'] as num?) ?? 0).toDouble();
    final double outstanding = outstandingOf(r);
    final double? minimum = (r['minimum_due'] as num?)?.toDouble();
    final int? dueAt = (r['due_at'] as num?)?.toInt();
    final int? cycleDay = (r['cycle_day'] as num?)?.toInt();
    final bool hidden = widget.state.numbersHidden;
    final String expected = nextStatementLabel(cycleDay);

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
                        cardName(r),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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
                          Text(
                            awaits
                                ? 'STATUS'
                                : (hasBill ? 'OUTSTANDING' : 'NO STATEMENT'),
                            style: Typo.label(skin.textFaint),
                          ),
                          const SizedBox(height: 4),
                          if (awaits)
                            Text(
                              kAwaitsNextCycle,
                              style: Typo.title(skin.positive, size: 20),
                            )
                          else if (!hasBill)
                            Text(
                              'No bill yet',
                              style: Typo.hero(skin.textDim, size: 30),
                            )
                          else
                            Text(
                              moneyMaybe(outstanding, hidden: hidden),
                              style: Typo.hero(
                                outstanding > 0.005 ? skin.text : skin.positive,
                                size: 34,
                              ),
                            ),
                          const SizedBox(height: 8),
                          if (awaits)
                            Text(
                              expected.isEmpty
                                  ? 'The last statement is settled. The next one '
                                        'has not been announced yet; it will appear '
                                        'here as soon as the issuer sends it.'
                                  : '$expected. The last statement is settled, so '
                                        'there is nothing due right now.',
                              style: Typo.body(
                                skin.textFaint,
                                size: 11.5,
                                height: 1.45,
                              ),
                            )
                          else if (!hasBill)
                            Text(
                              cycleDay == null
                                  ? 'No statement has been seen for this card yet. '
                                        'When one arrives, its amount and due date '
                                        'appear here.'
                                  : 'No statement has been seen yet. Statements '
                                        'for this card tend to arrive around the '
                                        '${ordinalDay(cycleDay)}.',
                              style: Typo.body(
                                skin.textFaint,
                                size: 11.5,
                                height: 1.45,
                              ),
                            )
                          else ...<Widget>[
                            if (due > 0) ...<Widget>[
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: LinearProgressIndicator(
                                  value: (paid / due).clamp(0, 1),
                                  minHeight: 6,
                                  backgroundColor: skin.lineSoft,
                                  valueColor: AlwaysStoppedAnimation<Color>(
                                    paid >= due ? skin.positive : skin.accent,
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),
                            ],
                            Wrap(
                              spacing: 22,
                              runSpacing: 10,
                              children: <Widget>[
                                if (dueAt != null)
                                  _Meta(
                                    label: dueLabel(dueAt, now),
                                    value: absoluteTime(dueAt).split(',').first,
                                    skin: skin,
                                  ),
                                if (minimum != null && minimum > 0)
                                  _Meta(
                                    label: 'minimum due',
                                    value: moneyMaybe(minimum, hidden: hidden),
                                    skin: skin,
                                  ),
                                if (paid > 0)
                                  _Meta(
                                    label: 'paid this cycle',
                                    value: moneyMaybe(paid, hidden: hidden),
                                    skin: skin,
                                    colour: skin.positive,
                                  ),
                                if (_row['total_limit'] != null)
                                  _Meta(
                                    label: 'total limit',
                                    value: moneyMaybe(
                                      ((_row['total_limit'] as num?) ?? 0).toDouble(),
                                      hidden: hidden,
                                    ),
                                    skin: skin,
                                  ),
                                if (_row['card_outstanding'] != null)
                                  _Meta(
                                    label: 'card outstanding',
                                    value: moneyMaybe(
                                      ((_row['card_outstanding'] as num?) ?? 0).toDouble(),
                                      hidden: hidden,
                                    ),
                                    skin: skin,
                                  ),
                                if (_row['total_limit'] != null &&
                                    _row['card_outstanding'] != null &&
                                    ((_row['total_limit'] as num?) ?? 0) > 0)
                                  _Meta(
                                    label: 'utilisation',
                                    value:
                                        '${((((_row['card_outstanding'] as num?) ?? 0) / ((_row['total_limit'] as num?) ?? 1)) * 100).clamp(0, 999).toStringAsFixed(0)}%',
                                    skin: skin,
                                  ),
                                _Meta(
                                  label: 'bill',
                                  value: moneyMaybe(due, hidden: hidden),
                                  skin: skin,
                                ),
                                if (settled)
                                  _Meta(
                                    label: 'status',
                                    value: 'settled',
                                    skin: skin,
                                    colour: skin.positive,
                                  ),
                              ],
                            ),
                            if (outstanding > 0.005 && due > 0) ...<Widget>[
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                onPressed: _markSettled,
                                icon: const Icon(Icons.done_all_rounded, size: 16),
                                label: const Text('Mark settled without an SMS'),
                              ),
                            ],
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    SectionHeader(
                      title: 'Repayments',
                      caption: _payments.isEmpty
                          ? 'None recorded for this cycle.'
                          : '${_payments.length} recorded, each counted once · '
                                'tap one for its SMS',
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
                          style: Typo.body(
                            skin.textFaint,
                            size: 11.5,
                            height: 1.5,
                          ),
                        ),
                      )
                    else
                      Glass(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          children: <Widget>[
                            for (final Map<String, Object?> p in _payments)
                              _PaymentRow(
                                row: p,
                                skin: skin,
                                hidden: hidden,
                                onTap: () => _openMessage(
                                  (p['message_id'] as num?)?.toInt(),
                                ),
                              ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 18),
                    SectionHeader(
                      title: 'Bill history',
                      caption: _bills.isEmpty
                          ? 'No statements recorded for this card yet.'
                          : '${_bills.length} '
                                '${_bills.length == 1 ? 'statement' : 'statements'} · '
                                'newest first · tap one for its SMS',
                    ),
                    if (_loading)
                      const Center(
                        child: Padding(
                          padding: EdgeInsets.all(20),
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    else if (_bills.isEmpty)
                      Glass(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          'Nothing here yet. When the issuer announces a statement, '
                          'its cycle is kept — even after it is paid — so the card '
                          'never quietly forgets a month.',
                          style: Typo.body(
                            skin.textFaint,
                            size: 11.5,
                            height: 1.5,
                          ),
                        ),
                      )
                    else
                      Glass(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          children: <Widget>[
                            for (final Map<String, Object?> bill in _bills)
                              _BillHistoryRow(
                                row: bill,
                                currentCycle: '${r['cycle_key'] ?? ''}',
                                paid:
                                    _paidByCycle['${bill['cycle_key'] ?? ''}'] ??
                                    0,
                                skin: skin,
                                hidden: hidden,
                                onTap: () => _openMessage(
                                  (bill['message_id'] as num?)?.toInt(),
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

/// One recorded repayment, tappable when the SMS behind it still exists.
class _PaymentRow extends StatelessWidget {
  const _PaymentRow({
    required this.row,
    required this.skin,
    required this.hidden,
    required this.onTap,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool hidden;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool traceable = row['message_id'] != null;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: traceable ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            children: <Widget>[
              Icon(Icons.south_west_rounded, size: 14, color: skin.positive),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  (row['source'] as String?) == 'manual'
                      ? 'Recorded by hand'
                      : (row['source'] as String?) == 'bank'
                          ? 'Bank debit'
                          : 'Card credit',
                  style: Typo.body(skin.text, size: 12.5),
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    moneyMaybe(
                      ((row['amount'] as num?) ?? 0).toDouble(),
                      hidden: hidden,
                    ),
                    style: Typo.num(
                      skin.text,
                      size: 13,
                      weight: FontWeight.w600,
                    ),
                  ),
                  Text(
                    dayLabel(((row['paid_at'] as num?) ?? 0).toInt()),
                    style: Typo.body(skin.textFaint, size: 9.5),
                  ),
                ],
              ),
              if (traceable) ...<Widget>[
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 15,
                  color: skin.textFaint,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// One statement in the card's history: cycle, amount, due date, and whether it
/// was actually paid.
class _BillHistoryRow extends StatelessWidget {
  const _BillHistoryRow({
    required this.row,
    required this.currentCycle,
    required this.paid,
    required this.skin,
    required this.hidden,
    required this.onTap,
  });

  final Map<String, Object?> row;
  final String currentCycle;
  final double paid;
  final Skin skin;
  final bool hidden;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String cycle = '${row['cycle_key'] ?? ''}';
    final double due = ((row['due_amount'] as num?) ?? 0).toDouble();
    final int? dueAt = (row['due_at'] as num?)?.toInt();
    final bool settled = due > 0 && paid >= due - 0.005;
    final bool traceable = row['message_id'] != null;
    final bool current = cycle.isNotEmpty && cycle == currentCycle;

    final String state;
    final Color stateColour;
    if (settled) {
      state = 'settled';
      stateColour = skin.positive;
    } else if (paid > 0) {
      state = '${moneyMaybe(paid, hidden: hidden)} paid';
      stateColour = skin.warning;
    } else {
      state = 'unpaid';
      stateColour = skin.textFaint;
    }

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: traceable ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                settled
                    ? Icons.check_circle_outline_rounded
                    : Icons.receipt_long_rounded,
                size: 15,
                color: settled ? skin.positive : skin.textFaint,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      current
                          ? '${cycleLabel(cycle)} · current'
                          : cycleLabel(cycle),
                      style: Typo.body(
                        skin.text,
                        size: 12.5,
                        weight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      dueAt == null
                          ? 'No due date recorded'
                          : 'due ${absoluteTime(dueAt).split(',').first}',
                      style: Typo.body(skin.textFaint, size: 10.5),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Text(
                    moneyMaybe(due, hidden: hidden),
                    style: Typo.num(
                      skin.text,
                      size: 13,
                      weight: FontWeight.w600,
                    ),
                  ),
                  Text(state, style: Typo.body(stateColour, size: 9.5)),
                ],
              ),
              if (traceable) ...<Widget>[
                const SizedBox(width: 6),
                Icon(
                  Icons.chevron_right_rounded,
                  size: 15,
                  color: skin.textFaint,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}


/// Every repayment that landed on a numberless card row, one per line.
///
/// The Cards list states the count and total; this is where the owner can act on
/// it. Assignment is manual on purpose: 0 of the 178 undrawn repayments in the
/// owner's backup named a card number, so any automatic rule would be inventing
/// evidence. The issuer's own cards are listed first.
class UnattributedPaymentsScreen extends StatefulWidget {
  const UnattributedPaymentsScreen({super.key, required this.state});

  final AppState state;

  @override
  State<UnattributedPaymentsScreen> createState() =>
      _UnattributedPaymentsScreenState();
}

class _UnattributedPaymentsScreenState
    extends State<UnattributedPaymentsScreen> {
  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  List<Map<String, Object?>> _cards = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows =
        await widget.state.store.unattributedPaymentRows();
    final List<Map<String, Object?>> cards =
        await widget.state.store.cardsWithTails();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _cards = cards;
      _loading = false;
    });
  }

  Future<void> _assign(Map<String, Object?> payment) async {
    final String issuer = '${payment['issuer'] ?? ''}'.toLowerCase();
    final List<Map<String, Object?>> matching = <Map<String, Object?>>[
      ..._cards.where((Map<String, Object?> c) =>
          '${c['issuer'] ?? ''}'.toLowerCase() == issuer),
      ..._cards.where((Map<String, Object?> c) =>
          '${c['issuer'] ?? ''}'.toLowerCase() != issuer),
    ];
    final int? cardId = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext ctx) {
        final Skin skin = SkinScope.of(ctx);
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  'Assign ${money((payment['amount'] as num?) ?? 0)} repayment',
                  style: Typo.title(skin.text, size: 17),
                ),
                const SizedBox(height: 4),
                Text(
                  'Pick the card this payment belongs to. It moves off the '
                  'numberless row and is counted once.',
                  style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                ),
                const SizedBox(height: 10),
                if (matching.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      'No card with a number is recorded yet. A card appears '
                      'after its first statement or payment SMS names it.',
                      style: Typo.body(skin.textFaint, size: 12),
                    ),
                  )
                else
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: <Widget>[
                        for (final Map<String, Object?> c in matching)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.credit_card_rounded,
                                size: 18, color: skin.accent),
                            title: Text(cardName(c),
                                style: Typo.body(skin.text, size: 13.5)),
                            subtitle: Text('${c['issuer'] ?? ''}',
                                style: Typo.body(skin.textFaint, size: 11)),
                            onTap: () =>
                                Navigator.of(ctx).pop((c['id'] as num).toInt()),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (cardId == null) return;
    final int paymentId = (payment['id'] as num).toInt();
    final bool ok = await widget.state.store.assignCardPayment(paymentId, cardId);
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(ok ? 'Payment assigned to the card' : 'Could not assign that payment'),
      ),
    );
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
                      child: Text('Unmatched repayments',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.title(skin.text, size: 17)),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : _rows.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(28),
                              child: Text(
                                'Every repayment is matched to a card.',
                                textAlign: TextAlign.center,
                                style: Typo.body(skin.textFaint, size: 12.5),
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: _rows.length + 1,
                            separatorBuilder: (BuildContext _, int _) =>
                                const SizedBox(height: 8),
                            itemBuilder: (BuildContext ctx, int i) {
                              if (i == 0) {
                                return Padding(
                                  padding: const EdgeInsets.only(bottom: 6),
                                  child: Text(
                                    'These repayments named no card number, so no tile '
                                    'counts them yet. Tap one to choose its card — the '
                                    'row moves to that card and every total follows.',
                                    style: Typo.body(skin.textFaint,
                                        size: 11.5, height: 1.45),
                                  ),
                                );
                              }
                              final Map<String, Object?> p = _rows[i - 1];
                              final int at =
                                  ((p['paid_at'] as num?) ?? 0).toInt();
                              return Glass(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 11),
                                onTap: () => _assign(p),
                                child: Row(
                                  children: <Widget>[
                                    Icon(Icons.south_west_rounded,
                                        size: 15, color: skin.positive),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            money((p['amount'] as num?) ?? 0),
                                            style: Typo.num(skin.text,
                                                size: 13.5,
                                                weight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '${p['issuer'] ?? ''} · ${dayLabel(at)} · '
                                            '${p['source'] ?? 'unknown'}',
                                            style: Typo.body(skin.textFaint,
                                                size: 10.5),
                                          ),
                                        ],
                                      ),
                                    ),
                                    Text('Assign',
                                        style: Typo.body(skin.accent, size: 12)),
                                    const SizedBox(width: 4),
                                    Icon(Icons.chevron_right_rounded,
                                        size: 16, color: skin.textFaint),
                                  ],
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
}
