/// Money: the passbook built from bank SMS.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/bank_names.dart';
import '../core/cards.dart';
import 'design.dart';
import 'cards_screen.dart';
import 'daily_spend_screen.dart';
import 'format.dart';
import 'inbox_screen.dart';
import 'money_detail_screen.dart';
import 'transaction_edit_sheet.dart';
import 'shell.dart';

class MoneyScreen extends StatefulWidget {
  const MoneyScreen({super.key, required this.state});

  final AppState state;

  @override
  State<MoneyScreen> createState() => _MoneyScreenState();
}

/// The exact rupee figure, always.
///
/// Above a lakh this used to switch to `moneyCompact` — `₹1L`, `₹19.4Cr` — and the
/// owner rejected that: a rounded shorthand makes them multiply back to find out
/// what they actually have, and "1L" is not what a bank statement says. Every
/// figure is now the real one in Indian grouping; the tile shrinks its type to fit
/// (see `StatTile`) instead of shortening the number.
String _short(num value) => money(value);

String _masked(bool hidden, String text) => hidden ? kHiddenMoney : text;

String _tile(num value) => _short(value);

String _tileSigned(num value) {
  final String prefix = value >= 0 ? '+' : '−';
  return '$prefix${_short(value.abs())}';
}

/// The label over the hero figure.
///
/// It used to read `SPENT`, over a number that was not spend: the tile now
/// answers "what happened to the money in my bank account", and a label that
/// still said SPENT sent the owner looking for a bug when a card bill payment
/// showed up in it.
const String kNetCashFlowLabel = 'NET CASH FLOW';

/// What the hero number means, word for word. The owner's own phrasing: card
/// purchases are money out of the card, and only leave the bank when the bill is
/// paid, so a total that adds both would count every purchase twice.
const String kNetCashFlowCaption =
    'money in minus money that left your bank; card spending counts when you pay the bill';

/// The hero figure as it is drawn: signed, compact above a lakh.
String netCashFlowHero(num value) => _tileSigned(value);

/// One bar per day for the spend chart, oldest first, quiet days as zeroes.
///
/// Pure and `nowMs`-injectable so a test can pin the day it is asking about: the
/// bug this replaced (`(today - i * dayMs) ~/ dayMs * dayMs`) only misbehaved
/// east of UTC, and a helper is the only way to prove that without a phone.
///
/// The lookup key is the **local** midnight itself. `spendByDay()` buckets by
/// local day start, and `today` here is built from local Y/M/D, so flooring the
/// key to a UTC multiple shifted it by the zone offset — on +05:30 every bar
/// missed its row and the chart drew zeroes.
List<double> dailySpendSeries(
  List<Map<String, Object?>> rows, {
  required int span,
  int? nowMs,
}) {
  const int dayMs = 86400000;
  final DateTime now =
      DateTime.fromMillisecondsSinceEpoch(nowMs ?? DateTime.now().millisecondsSinceEpoch);
  final int today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
  final Map<int, double> byDay = <int, double>{
    for (final Map<String, Object?> row in rows)
      ((row['day'] as num?) ?? 0).toInt(): ((row['amount'] as num?) ?? 0).toDouble(),
  };
  return <double>[
    for (int i = span - 1; i >= 0; i--) byDay[today - i * dayMs] ?? 0,
  ];
}

class _MoneyScreenState extends State<MoneyScreen> {
  Future<void> _openTxnMessage(
      BuildContext context, Map<String, Object?> row) async {
    final int? messageId = (row['message_id_ref'] as num?)?.toInt();
    if (messageId == null) {
      // The row exists but its source message is gone (deleted, or imported
      // before ids were recorded). Show what was parsed instead of nothing.
      await showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        builder: (BuildContext context) => _TxnSheet(row: row),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MessageDetailScreen(
          state: widget.state,
          message: <String, Object?>{
            'id': row['message_id_ref'],
            'sender': row['sender'] ?? '',
            'body': row['body'] ?? '',
            'received_at': row['received_at'] ?? row['occurred_at'] ?? 0,
            'category': row['message_category'] ?? 'transaction',
            'starred': row['starred'] ?? 0,
            'read': 1,
          },
        ),
      ),
    );
  }

  Future<void> _openKind(String kind, String title, String caption) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: widget.state,
          title: title,
          caption: caption,
          loader: () => widget.state.store
              .transactionsOfKind(kind, sinceMs: _sinceMs()),
          // The list is capped so the screen opens promptly; the count and total
          // behind the header come from the same aggregate the tile reads, so the
          // two numbers on one screen cannot contradict each other.
          totals: () => widget.state.store
              .movementTotals(kind, sinceMs: _sinceMs()),
        ),
      ),
    );
    await _load();
  }

  Future<void> _openCardDetail(Map<String, Object?> card) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => CardDetailScreen(state: widget.state, row: card),
      ),
    );
    await _load();
  }

  /// The rows behind one slice of "Where it went".
  Future<void> _openCategory(String name) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: widget.state,
          title: titleCase(name.replaceAll('_', ' ')),
          caption: 'Every payment in this category. Tap one to read the SMS.',
          loader: () => widget.state.store
              .transactions(category: name, sinceMs: _sinceMs()),
          // Same window, same category filter as the loader above, but counted
          // over every row: the list is capped at 200, so the header has to ask
          // rather than add up the page it happened to draw.
          totals: () => widget.state.store
              .filteredTotals(category: name, sinceMs: _sinceMs()),
        ),
      ),
    );
  }

  /// The rows behind one merchant.
  Future<void> _openMerchant(String name) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: widget.state,
          title: name,
          caption: 'Every payment to this merchant. Tap one to read the SMS.',
          loader: () => widget.state.store
              .transactions(merchant: name, sinceMs: _sinceMs()),
          // `name` is the stored merchant value (the parser's title case, e.g.
          // "Swiggy") and is passed through untouched: `filteredTotals` matches
          // the same `COALESCE(t.merchant, 'Unknown')` the loader does, so a
          // re-cased or re-trimmed name here would silently total a different set.
          totals: () => widget.state.store
              .filteredTotals(merchant: name, sinceMs: _sinceMs()),
        ),
      ),
    );
  }

  Future<void> _renameAccount(Map<String, Object?> row) async {
    final String key = '${row['account_key'] ?? ''}';
    if (key.isEmpty) return;
    final TextEditingController c = TextEditingController(
      text: '${row['label'] ?? ''}',
    );
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Rename account'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: c,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Name shown on Money',
                hintText: 'e.g. HDFC Salary',
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Leave empty to go back to the bank name and last four digits.',
              style: TextStyle(fontSize: 11, color: Colors.grey[500]),
            ),
          ],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.state.store.setAccountLabel(key, c.text.trim());
      await _load();
    }
    c.dispose();
  }

  Future<void> _openCards() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => CardsScreen(state: widget.state),
      ),
    );
    await _load();
  }

  Future<void> _openDaily() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => DailySpendScreen(state: widget.state),
      ),
    );
  }

  int? _sinceMs() => _days == 0
      ? null
      : DateTime.now().millisecondsSinceEpoch - _days * 86400000;

  int _days = 30;
  Map<String, Object?> _summary = <String, Object?>{};
  List<Map<String, Object?>> _byCategory = <Map<String, Object?>>[];
  List<Map<String, Object?>> _byDay = <Map<String, Object?>>[];
  List<Map<String, Object?>> _merchants = <Map<String, Object?>>[];
  List<Map<String, Object?>> _transactions = <Map<String, Object?>>[];
  List<Map<String, Object?>> _accounts = <Map<String, Object?>>[];
  List<Map<String, Object?>> _cardCycles = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final int? since =
        _days == 0 ? null : DateTime.now().subtract(Duration(days: _days)).millisecondsSinceEpoch;
    final Map<String, Object?> summary = await widget.state.store.ledgerSummary(sinceMs: since);
    final List<Map<String, Object?>> byCategory =
        await widget.state.store.spendByCategory(sinceMs: since);
    final List<Map<String, Object?>> byDay = await widget.state.store.spendByDay(
      sinceMs: DateTime.now().subtract(Duration(days: _days == 0 ? 90 : _days)).millisecondsSinceEpoch,
    );
    final List<Map<String, Object?>> merchants =
        await widget.state.store.merchantSpend(sinceMs: since);
    final List<Map<String, Object?>> transactions =
        await widget.state.store.transactions(sinceMs: since);
    // Every account, not just the last one to speak: the owner holds more than
    // one, and a single tile silently swapped a savings balance for whatever
    // message arrived most recently.
    final List<Map<String, Object?>> accounts =
        await widget.state.store.latestBalances();
    // Cards come from the card tables, not from the transaction ledger: a limit
    // is credit and a statement is a debt, and neither belongs in "accounts".
    final List<Map<String, Object?>> cardCycles =
        await widget.state.store.cardCycles();
    if (!mounted) return;
    setState(() {
      _summary = summary;
      _byCategory = byCategory;
      _byDay = byDay;
      _merchants = merchants;
      _transactions = transactions;
      _accounts = accounts;
      _cardCycles = cardCycles;
      _loading = false;
    });
  }

  /// Fill the days between the oldest transaction and today, so the chart shows
  /// quiet days as gaps rather than compressing them away.
  List<double> _dailySeries() => dailySpendSeries(_byDay, span: _days == 0 ? 90 : _days);

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final AppState state = widget.state;
    final double debit = ((_summary['debit'] as num?) ?? 0).toDouble();
    final double credit = ((_summary['credit'] as num?) ?? 0).toDouble();
    // The hero is money that actually moved in or out of a bank account.
    // `net` (credit − card spend) is still returned by the store for old callers
    // but it is the wrong figure: it never sees a card bill payment, a loan
    // instalment or an ATM withdrawal, the three largest things that hit a
    // balance. Reading it here is what printed a wrong number under a label that
    // said SPENT.
    final double cashNet = ((_summary['cash_net'] as num?) ?? 0).toDouble();
    final double cardPayments = ((_summary['card_payments'] as num?) ?? 0).toDouble();
    final double loanPayments = ((_summary['loan_payments'] as num?) ?? 0).toDouble();
    final int count = ((_summary['count'] as num?) ?? 0).toInt();
    final List<double> series = _dailySeries();

    return PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Money',
            caption: count == 0
                ? 'No bank messages parsed yet'
                : count == 1
                    ? '1 movement parsed from bank SMS'
                    : '$count movements parsed from bank SMS',
            actions: <Widget>[
              // One tap hides every figure; it is the difference between showing
              // someone a message and showing them your spending.
              RoundButton(
                icon: widget.state.numbersHidden
                    ? Icons.visibility_off_rounded
                    : Icons.visibility_rounded,
                tooltip: widget.state.numbersHidden ? 'Show figures' : 'Hide figures',
                color: widget.state.numbersHidden ? skin.accent : null,
                onPressed: () async {
                  // With the fingerprint lock armed, the eye asks for the
                  // fingerprint instead of simply revealing.
                  if (widget.state.biometricLock && !widget.state.balanceUnlocked) {
                    await widget.state.unlockBalance();
                  } else {
                    await widget.state.toggleHideNumbers();
                  }
                },
              ),
            ],
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : LayoutBuilder(builder: (BuildContext bctx, BoxConstraints box) {
                    // Two columns need room for both: at 900 the money column
                    // still gets ~660px beside a 320px card column. Below that
                    // the cards stay a section inside the money list, exactly
                    // where they were — a column is a responsive intention, not
                    // a reason to squeeze either side.
                    final bool wide = box.maxWidth >= 900 && _cardCycles.isNotEmpty;
                    final List<Widget> moneyColumn = <Widget>[
                      Row(
                        children: <Widget>[
                          for (final MapEntry<String, int> entry in <String, int>{
                            '7 days': 7,
                            '30 days': 30,
                            '90 days': 90,
                            'All': 0,
                          }.entries)
                            Padding(
                              padding: const EdgeInsets.only(right: 7),
                              child: FilterPill(
                                label: entry.key,
                                selected: _days == entry.value,
                                onTap: () {
                                  setState(() => _days = entry.value);
                                  _load();
                                },
                              ),
                            ),
                        ],
                      ),
                      // A wide screen has room for the cards beside the money,
                      // so they lead the column. On a phone they stay inline
                      // further down, exactly as before. One widget, one set of
                      // figures.
                      const SizedBox(height: 14),
                      Glass(
                        padding: const EdgeInsets.all(18),
                        glow: skin.accent,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(kNetCashFlowLabel, style: Typo.label(skin.textFaint)),
                            const SizedBox(height: 4),
                            // The hero is now an exact rupee figure, which can be
                            // nine characters longer than "₹19.4Cr". Scale it down
                            // rather than abbreviate: the number is the point.
                            FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(
                                  _masked(state.numbersHidden,
                                      netCashFlowHero(cashNet)),
                                  maxLines: 1,
                                  style: Typo.hero(
                                      cashNet >= 0 ? skin.text : skin.danger,
                                      size: 38)),
                            ),
                            const SizedBox(height: 6),
                            // The number the owner asked for is "what happened to
                            // my money", not "what did I spend on a card". Saying
                            // so under it stops the hero being read as spend —
                            // and stops someone concluding the app lost a
                            // payment.
                            Text(kNetCashFlowCaption,
                                style: Typo.body(skin.textFaint, size: 11)),
                            const SizedBox(height: 12),
                            Row(
                              children: <Widget>[
                                Expanded(
                                  child: StatTile(
                                    value: _masked(state.numbersHidden, _tile(credit)),
                                    label: 'received',
                                    color: skin.positive,
                                    icon: Icons.south_west_rounded,
                                  ),
                                ),
                                Expanded(
                                  child: StatTile(
                                    value: _masked(state.numbersHidden, _tileSigned(cashNet)),
                                    label: 'net cash flow',
                                    color: cashNet >= 0 ? skin.positive : skin.danger,
                                    icon: Icons.balance_rounded,
                                  ),
                                ),
                              ],
                            ),
                            // Spending did not disappear when the hero changed:
                            // the card purchases are still here, and still
                            // tappable to their own SMS, because a figure you
                            // cannot drill into is a figure you have to trust.
                            if (debit > 0) ...<Widget>[
                              const SizedBox(height: 12),
                              InkWell(
                                onTap: () => _openKind('spend', 'Spent',
                                    'Card and UPI purchases. They reach the cash '
                                    'total above only when the card bill is paid.'),
                                borderRadius: BorderRadius.circular(8),
                                child: Row(
                                  children: <Widget>[
                                    Icon(Icons.shopping_bag_rounded,
                                        size: 14, color: skin.accent2),
                                    const SizedBox(width: 7),
                                    Text('Spent on cards & UPI',
                                        style: Typo.body(skin.textFaint, size: 11.5)),
                                    const Spacer(),
                                    Text(
                                      _masked(state.numbersHidden, money(debit)),
                                      style: Typo.num(skin.textDim, size: 13,
                                          weight: FontWeight.w600),
                                    ),
                                    const SizedBox(width: 6),
                                    Icon(Icons.chevron_right_rounded,
                                        size: 15, color: skin.textFaint),
                                  ],
                                ),
                              ),
                            ],
                            if (cardPayments > 0) ...<Widget>[
                              const SizedBox(height: 12),
                              InkWell(
                                onTap: () => _openKind('card_payment',
                                    'Paid to cards',
                                    'Card bill payments are money out, but not spending.'),
                                borderRadius: BorderRadius.circular(8),
                                child: Row(
                                children: <Widget>[
                                  Icon(Icons.credit_card_rounded, size: 14, color: skin.accent2),
                                  const SizedBox(width: 7),
                                  Text('Paid to cards',
                                      style: Typo.body(skin.textFaint, size: 11.5)),
                                  const Spacer(),
                                  Text(
                                    _masked(state.numbersHidden, money(cardPayments)),
                                    style: Typo.num(skin.textDim, size: 13, weight: FontWeight.w600),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(Icons.chevron_right_rounded,
                                      size: 15, color: skin.textFaint),
                                ],
                              ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'Card bill payments are money out, but not spending.',
                                style: Typo.body(skin.textFaint, size: 10.5),
                              ),
                            ],
                            if (loanPayments > 0) ...<Widget>[
                              const SizedBox(height: 10),
                              InkWell(
                                onTap: () => _openKind('loan_payment',
                                    'Loan instalments',
                                    'An EMI pays down a loan; it is not a purchase.'),
                                borderRadius: BorderRadius.circular(8),
                                child: Row(
                                children: <Widget>[
                                  Icon(Icons.account_balance_rounded,
                                      size: 14, color: skin.accent2),
                                  const SizedBox(width: 7),
                                  Text('Loan instalments',
                                      style: Typo.body(skin.textFaint, size: 11.5)),
                                  const Spacer(),
                                  Text(
                                    _masked(state.numbersHidden, money(loanPayments)),
                                    style: Typo.num(skin.textDim, size: 13,
                                        weight: FontWeight.w600),
                                  ),
                                  const SizedBox(width: 6),
                                  Icon(Icons.chevron_right_rounded,
                                      size: 15, color: skin.textFaint),
                                ],
                              ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                'An EMI pays down a loan; it is not a purchase.',
                                style: Typo.body(skin.textFaint, size: 10.5),
                              ),
                            ],
                          ],
                        ),
                      ),
                      // Balances live outside the hero card, as their own
                      // section: they are a different question from "what did I
                      // spend", and there can be more than one.
                      if (_accounts.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 18),
                        SectionHeader(
                          title: 'Accounts',
                          caption: _accounts.length == 1
                              ? 'Balance from your bank messages'
                              : '${_accounts.length} accounts, each with its own balance',
                          trailing: widget.state.biometricLock &&
                                  !widget.state.balanceUnlocked
                              ? TextButton.icon(
                                  onPressed: () async {
                                    await widget.state.unlockBalance();
                                  },
                                  icon: const Icon(Icons.fingerprint_rounded, size: 15),
                                  label: Text('Reveal',
                                      style: Typo.body(skin.accent, size: 11.5)),
                                )
                              : null,
                        ),
                        Glass(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Column(
                            children: <Widget>[
                              for (final Map<String, Object?> account in _accounts)
                                _AccountRow(
                                  row: account,
                                  skin: skin,
                                  hidden: state.numbersHidden,
                                  last: account == _accounts.last,
                                  onTap: () => _renameAccount(account),
                                ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 6, left: 4),
                          child: Text(
                            'Savings and current accounts only — card limits and '
                            'statement dues are below, under Cards.',
                            style: Typo.body(skin.textFaint, size: 10, height: 1.4),
                          ),
                        ),
                      ],
                      // Cards sit under Money but are their own kind of thing: a
                      // statement is a debt with a date, a balance is money you
                      // hold. Each tile opens the card's own page.
                      // On a phone the cards are a section here; on a wide
                      // screen they are the top-right column above. One widget,
                      // so the figures cannot differ.
                      if (_cardCycles.isNotEmpty && !wide) ...<Widget>[
                        const SizedBox(height: 18),
                        _CardsColumn(
                          cycles: _cardCycles,
                          skin: skin,
                          hidden: state.numbersHidden,
                          onOpenAll: _openCards,
                          onOpenCard: _openCardDetail,
                        ),
                      ],
                      if (debit > 0) ...<Widget>[
                        const SizedBox(height: 18),
                        SectionHeader(
                          title: 'Daily spend',
                          caption: _days == 0 ? 'Last 90 days' : 'Last $_days days',
                        ),
                        Glass(
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                          child: InkWell(
                            onTap: _openDaily,
                            child: Column(
                              children: <Widget>[
                                // The detailed chart comes first: how much, when,
                                // and whether that is unusual for you.
                                SpendChart(
                                  values: series,
                                  labels: <String>[],
                                  skin: skin,
                                  height: 148,
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: <Widget>[
                                    Text('Tap for day by day',
                                        style: Typo.body(skin.textFaint, size: 10.5)),
                                    const Spacer(),
                                    Icon(Icons.chevron_right_rounded,
                                        size: 15, color: skin.textFaint),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      if (_byCategory.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 18),
                        const SectionHeader(title: 'Where it went'),
                        Glass(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            children: <Widget>[
                              // Indexed, not indexOf: identical map literals from
                              // the query are distinct objects, and a -1 index
                              // silently selected the last palette entry for
                              // every row.
                              for (int i = 0; i < _byCategory.length && i < 6; i++)
                                _CategoryRow(
                                  row: _byCategory[i],
                                  peak: ((_byCategory.first['amount'] as num?) ?? 1).toDouble(),
                                  skin: skin,
                                  index: i,
                                  onTap: () => _openCategory(
                                      '${_byCategory[i]['name'] ?? 'other'}'),
                                ),
                            ],
                          ),
                        ),
                      ],
                      if (_merchants.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 18),
                        const SectionHeader(title: 'Top merchants'),
                        Glass(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Column(
                            children: <Widget>[
                              for (int i = 0; i < _merchants.length; i++)
                                _MerchantRow(
                                  index: i,
                                  row: _merchants[i],
                                  skin: skin,
                                  onTap: () =>
                                      _openMerchant('${_merchants[i]['name'] ?? 'Unknown'}'),
                                ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 18),
                      SectionHeader(
                        title: 'Movements',
                        caption: _transactions.isEmpty
                            ? 'Bank SMS with an amount and a debit or credit word are picked up automatically.'
                            : '${_transactions.length} parsed',
                      ),
                      if (_transactions.isEmpty)
                        Glass(
                          padding: const EdgeInsets.all(20),
                          child: Text(
                            'Nothing parsed in this range. Try a wider window, or sync the device inbox from Settings.',
                            style: Typo.body(skin.textDim, size: 12.5, height: 1.5),
                          ),
                        )
                      else
                        Glass(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Column(
                            children: <Widget>[
                              for (int i = 0; i < _transactions.length && i < 80; i++)
                                _TxnRow(
                                  row: _transactions[i],
                                  skin: skin,
                                  first: i == 0,
                                  // Never a dead tap: a row with no message id
                                  // still has parsed fields worth showing.
                                  onTap: () => _openTxnMessage(context, _transactions[i]),
                                  onEdit: _transactions[i]['card_id'] == null
                                      ? () => showTransactionEditSheet(
                                            context: context,
                                            state: widget.state,
                                            row: _transactions[i],
                                            onChanged: _load,
                                          )
                                      : null,
                                ),
                            ],
                          ),
                        ),
                    ];
                    // The money column: the range pills, the hero, accounts,
                    // the chart, where it went, merchants, movements.
                    final Widget moneyList = ListView(
                      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                      children: moneyColumn,
                    );
                    if (!wide) return moneyList;
                    // Wide: the cards get their own column beside the money.
                    // Nothing about what they compute changes — this is the same
                    // _CardsColumn widget drawing the same `cardCycles` rows it
                    // drew inside the list, so a figure cannot differ between
                    // the two layouts.
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(child: moneyList),
                        SizedBox(
                          width: 330,
                          child: ListView(
                            padding: const EdgeInsets.fromLTRB(0, 0, 16, 28),
                            children: <Widget>[
                              const SizedBox(height: 44),
                              _CardsColumn(
                                cycles: _cardCycles,
                                skin: skin,
                                hidden: state.numbersHidden,
                                onOpenAll: _openCards,
                                onOpenCard: _openCardDetail,
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  }),
          ),
        ],
      ),
    );
  }
}

/// The cards, as their own block.
///
/// One widget for both layouts: on a phone it is a section inside the money
/// list, on a wide screen it is the right-hand column. Sharing it is what keeps
/// the two layouts from showing different figures.
class _CardsColumn extends StatelessWidget {
  const _CardsColumn({
    required this.cycles,
    required this.skin,
    required this.hidden,
    required this.onOpenAll,
    required this.onOpenCard,
  });

  final List<Map<String, Object?>> cycles;
  final Skin skin;
  final bool hidden;
  final VoidCallback onOpenAll;
  final void Function(Map<String, Object?> card) onOpenCard;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SectionHeader(
          title: 'Cards',
          caption: 'Statement dues — not spending, and not a balance.',
          trailing: TextButton(
            onPressed: onOpenAll,
            child: Text('Bills & due dates',
                style: Typo.body(skin.accent, size: 11.5)),
          ),
        ),
        Glass(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            children: <Widget>[
              for (final Map<String, Object?> card in cycles)
                _CardTile(
                  row: card,
                  skin: skin,
                  hidden: hidden,
                  onTap: () => onOpenCard(card),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _CategoryRow extends StatelessWidget {
  const _CategoryRow({
    required this.row,
    required this.peak,
    required this.skin,
    required this.index,
    required this.onTap,
  });

  final Map<String, Object?> row;
  final double peak;
  final Skin skin;
  final int index;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String name = (row['name'] as String?) ?? 'other';
    final double amount = ((row['amount'] as num?) ?? 0).toDouble();
    final List<Color> palette = <Color>[
      skin.accent,
      skin.accent2,
      skin.accent3,
      skin.positive,
      skin.warning,
    ];
    final Color color = palette[(index < 0 ? 0 : index) % palette.length];
    final double fraction = peak <= 0 ? 0 : (amount / peak).clamp(0.0, 1.0);
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Padding(
      padding: const EdgeInsets.only(bottom: 9, top: 2),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 96,
            child: Text(
              titleCase(name.replaceAll('_', ' ')),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Typo.body(skin.textDim, size: 12),
            ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (BuildContext context, BoxConstraints box) {
                final double track = box.maxWidth;
                return SizedBox(
                  height: 7,
                  child: Stack(
                    children: <Widget>[
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: skin.line,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: track * (fraction == 0 ? 0.02 : fraction),
                        height: 7,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(4),
                            gradient: LinearGradient(
                              colors: <Color>[color.withValues(alpha: 0.5), color],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          const SizedBox(width: 10),
          SizedBox(
            width: 66,
            child: Text(
              money(amount),
              textAlign: TextAlign.right,
              style: Typo.num(skin.text, size: 12, weight: FontWeight.w600),
            ),
          ),
        ],
      ),
      ),
    );
  }
}

class _MerchantRow extends StatelessWidget {
  const _MerchantRow({
    required this.index,
    required this.row,
    required this.skin,
    required this.onTap,
  });

  final int index;
  final Map<String, Object?> row;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      child: Row(
        children: <Widget>[
          SizedBox(
            width: 18,
            child: Text(
              '${index + 1}',
              style: Typo.num(skin.textFaint, size: 11, weight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Text(
              '${row['name']}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Typo.body(skin.text, size: 13),
            ),
          ),
          Text(
            money(((row['amount'] as num?) ?? 0).toDouble()),
            style: Typo.num(skin.text, size: 13, weight: FontWeight.w600),
          ),
          const SizedBox(width: 6),
          Icon(Icons.chevron_right_rounded, size: 15, color: skin.textFaint),
        ],
      ),
      ),
    );
  }
}

/// What was parsed from a movement whose source SMS is no longer available.
class _TxnSheet extends StatelessWidget {
  const _TxnSheet({required this.row});

  final Map<String, Object?> row;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final bool credit = (row['direction'] as String?) == 'credit';
    final int at = ((row['occurred_at'] as num?) ?? 0).toInt();
    final List<(String, String)> facts = <(String, String)>[
      ('Amount', '${credit ? '+' : '−'}${money(((row['amount'] as num?) ?? 0).toDouble())}'),
      ('When', dayLabel(at)),
      if ((row['merchant'] as String?)?.trim().isNotEmpty == true)
        ('Merchant', '${row['merchant']}'),
      if ((row['account'] as String?)?.trim().isNotEmpty == true)
        ('Account', '${row['account']}'),
      if ((row['method'] as String?)?.trim().isNotEmpty == true)
        ('Method', '${row['method']}'),
      if ((row['instrument'] as String?)?.trim().isNotEmpty == true)
        ('Instrument', '${row['instrument']}'),
      if ((row['kind'] as String?)?.trim().isNotEmpty == true)
        ('Kind', '${row['kind']}'),
      if ((row['category'] as String?)?.trim().isNotEmpty == true)
        ('Category', '${row['category']}'),
    ];
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('Parsed from a bank SMS', style: Typo.title(skin.text, size: 16)),
            const SizedBox(height: 4),
            Text(
              'The original message is no longer in the inbox, so this is what '
              'SMSGrid understood from it.',
              style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
            ),
            const SizedBox(height: 14),
            for (final (String label, String value) in facts)
              Padding(
                padding: const EdgeInsets.only(bottom: 7),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 92,
                      child: Text(label, style: Typo.body(skin.textFaint, size: 12)),
                    ),
                    Expanded(
                      child: Text(value,
                          style: Typo.body(skin.text, size: 12.5,
                              weight: FontWeight.w500)),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One account and the last balance a bank message reported for it.
class _AccountRow extends StatelessWidget {
  const _AccountRow({
    required this.row,
    required this.skin,
    required this.hidden,
    required this.last,
    this.onTap,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool hidden;
  final bool last;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final String raw = (row['account'] as String?)?.trim() ?? '';
    // The bank and the last four, in that order — "Kotak ••1547". `label` is
    // built by the store from the stored bank and tail; the fallbacks below only
    // cover a row that predates the migration and somehow survived it.
    final String name = (row['label'] as String?)?.trim().isNotEmpty == true
        ? (row['label']! as String)
        : accountLabel(bank: row['bank'] as String?, tail: raw);
    final int at = ((row['occurred_at'] as num?) ?? 0).toInt();
    final double balance = ((row['balance'] as num?) ?? 0).toDouble();
    return Column(
      children: <Widget>[
        InkWell(
          onTap: onTap,
          child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          child: Row(
            children: <Widget>[
              Icon(Icons.account_balance_rounded, size: 15, color: skin.accent3),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(skin.text, size: 13,
                            weight: FontWeight.w500)),
                    Text('as of ${dayLabel(at)}',
                        style: Typo.body(skin.textFaint, size: 10.5)),
                  ],
                ),
              ),
              Text(hidden ? kHiddenMoney : money(balance),
                  style: Typo.num(skin.text, size: 14, weight: FontWeight.w700)),
            ],
          ),
        ),
        ),
        if (!last) Divider(height: 1, color: skin.lineSoft),
      ],
    );
  }
}

/// One credit card in the Money list, opening its own page.
class _CardTile extends StatelessWidget {
  const _CardTile({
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
    final String issuer = '${row['issuer'] ?? 'card'}'.toUpperCase();
    final String? last4 = row['last4'] as String?;
    final String? label = row['label'] as String?;
    final String name = <String>[
      issuer,
      if (last4 != null && last4.isNotEmpty) last4,
      if (label != null && label.isNotEmpty) label,
    ].join(' · ');

    final String cycle = (row['cycle_key'] as String?) ?? '';
    final int? dueAt = (row['due_at'] as num?)?.toInt();
    final double outstanding =
        ((row['outstanding'] as num?) ?? 0).toDouble();
    // A settled statement that is more than ten days past its due date is
    // history: the card is between statements and must not keep showing it.
    final bool awaiting = cycle.isNotEmpty &&
        billAwaitsNextCycle(
          cycleKey: cycle,
          dueAt: dueAt,
          outstanding: outstanding,
          nowMs: DateTime.now().millisecondsSinceEpoch,
        );

    final String figure = awaiting
        ? 'New cycle'
        : outstanding > 0
            ? (hidden ? kHiddenMoney : money(outstanding))
            : 'No due';
    final String sub = awaiting
        ? 'statement awaited'
        : dueAt != null
            ? 'due ${dayLabel(dueAt)}'
            : 'no statement yet';

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: <Widget>[
            Icon(Icons.credit_card_rounded, size: 15, color: skin.accent2),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.text, size: 13,
                          weight: FontWeight.w500)),
                  Text(sub,
                      style: Typo.body(skin.textFaint, size: 10.5)),
                ],
              ),
            ),
            Text(figure,
                style: Typo.num(
                  awaiting ? skin.textFaint : skin.text,
                  size: 13.5,
                  weight: FontWeight.w600,
                )),
            const SizedBox(width: 6),
            Icon(Icons.chevron_right_rounded, size: 15, color: skin.textFaint),
          ],
        ),
      ),
    );
  }
}

class _TxnRow extends StatelessWidget {
  const _TxnRow({
    required this.row,
    required this.skin,
    required this.first,
    this.onTap,
    this.onEdit,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool first;
  final VoidCallback? onTap;
  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final bool credit = (row['direction'] as String?) == 'credit';
    final double amount = ((row['amount'] as num?) ?? 0).toDouble();
    final int occurred = ((row['occurred_at'] as num?) ?? 0).toInt();
    final String? merchant = (row['merchant'] as String?)?.trim();
    final String title = (merchant != null && merchant.isNotEmpty)
        ? merchant
        : (credit ? 'Credit' : 'Debit');

    return Column(
      children: <Widget>[
        if (!first) Divider(height: 1, color: skin.lineSoft),
        InkWell(
          onTap: onTap,
          child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: <Widget>[
              Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(9),
                  color: (credit ? skin.positive : skin.accent2).withValues(alpha: 0.10),
                ),
                child: Icon(
                  credit ? Icons.south_west_rounded : Icons.north_east_rounded,
                  size: 14,
                  color: credit ? skin.positive : skin.accent2,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.text, size: 13, weight: FontWeight.w500),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      '${dayLabel(occurred)} · ${(row['category'] ?? 'other')}',
                      style: Typo.body(skin.textFaint, size: 10.5),
                    ),
                  ],
                ),
              ),
              Text(
                '${credit ? '+' : '−'}${money(amount.abs())}',
                style: Typo.num(
                  credit ? skin.positive : skin.text,
                  size: 13,
                  weight: FontWeight.w600,
                ),
              ),
              if (onEdit != null) ...<Widget>[
                const SizedBox(width: 2),
                IconButton(
                  tooltip: 'Edit transaction',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  icon: Icon(Icons.edit_outlined, size: 15, color: skin.textFaint),
                  onPressed: onEdit,
                ),
              ],
            ],
          ),
        ),
        ),
      ],
    );
  }
}
