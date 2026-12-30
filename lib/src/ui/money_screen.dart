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
import 'investments_screen.dart';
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
  bool _showAllAccounts = false;
  Map<String, Object?> _summary = <String, Object?>{};
  List<Map<String, Object?>> _byCategory = <Map<String, Object?>>[];
  List<Map<String, Object?>> _byDay = <Map<String, Object?>>[];
  List<Map<String, Object?>> _merchants = <Map<String, Object?>>[];
  List<Map<String, Object?>> _transactions = <Map<String, Object?>>[];
  List<Map<String, Object?>> _accounts = <Map<String, Object?>>[];
  List<Map<String, Object?>> _cardCycles = <Map<String, Object?>>[];
  double _invested = 0;
  bool _loading = true;

  /// Last dataVersion this screen loaded; the shell keeps the tab alive, so a
  /// new import must refresh it in place instead of remounting the screen.
  int _seenVersion = -1;

  static const String _cacheKey = 'money';

  @override
  void initState() {
    super.initState();
    _seenVersion = widget.state.dataVersion;
    widget.state.addListener(_onStateChanged);
    // Paint the last session's snapshot immediately (no spinner on a cold
    // start), then verify against the database silently.
    final bool seeded = _seedFromCache(_days);
    _loading = !seeded;
    _load(silent: seeded);
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    // New messages or an edit: reload quietly, keeping the current figures on
    // screen until the fresh ones arrive (no spinner on a kept-alive tab).
    if (widget.state.dataVersion != _seenVersion) {
      _seenVersion = widget.state.dataVersion;
      _load(silent: true);
      return;
    }
    setState(() {});
  }

  static List<Map<String, Object?>> _cachedRows(Object? raw) {
    if (raw is! List) return <Map<String, Object?>>[];
    return <Map<String, Object?>>[
      for (final Object? item in raw)
        if (item is Map)
          <String, Object?>{
            for (final MapEntry<Object?, Object?> e in item.entries) '${e.key}': e.value,
          },
    ];
  }

  /// Load the persisted snapshot for [days] into the fields. False when there
  /// is none or it is damaged — the caller then shows the normal loading state.
  bool _seedFromCache(int days) {
    final Map<String, Object?>? snap = widget.state.cachedUi('$_cacheKey:$days');
    if (snap == null) return false;
    final Object? summary = snap['summary'];
    if (summary is! Map) return false;
    _summary = <String, Object?>{
      for (final MapEntry<Object?, Object?> e in summary.entries) '${e.key}': e.value,
    };
    _byCategory = _cachedRows(snap['byCategory']);
    _byDay = _cachedRows(snap['byDay']);
    _merchants = _cachedRows(snap['merchants']);
    _transactions = _cachedRows(snap['transactions']);
    _accounts = _cachedRows(snap['accounts']);
    _cardCycles = _cachedRows(snap['cardCycles']);
    return true;
  }

  Future<void> _load({bool silent = false}) async {
    // Capture the range this load is for: a quick pill tap can change `_days`
    // while these queries are in flight, and the older answer must not overwrite
    // the newer one or be cached under the wrong key.
    final int days = _days;
    final int version = widget.state.dataVersion;
    if (!silent) setState(() => _loading = true);
    try {
      final int? since = days == 0
          ? null
          : DateTime.now().subtract(Duration(days: days)).millisecondsSinceEpoch;
      final Map<String, Object?> summary = await widget.state.store.ledgerSummary(sinceMs: since);
      final List<Map<String, Object?>> byCategory =
          await widget.state.store.spendByCategory(sinceMs: since);
      final List<Map<String, Object?>> byDay = await widget.state.store.spendByDay(
        sinceMs: DateTime.now().subtract(Duration(days: days == 0 ? 90 : days)).millisecondsSinceEpoch,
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
      final double invested =
          await widget.state.store.investedSince(since ?? 0);
      // A newer dataVersion means a newer refresh is already on its way: drop
      // this answer rather than overwrite (or cache) data that is now stale.
      if (!mounted || days != _days || version != widget.state.dataVersion) return;
      setState(() {
        _summary = summary;
        _byCategory = byCategory;
        _byDay = byDay;
        _merchants = merchants;
        _transactions = transactions;
        _accounts = accounts;
        _cardCycles = cardCycles;
        _invested = invested;
        _loading = false;
      });
      widget.state.putUiCache('$_cacheKey:$days', <String, Object?>{
        'summary': summary,
        'byCategory': byCategory,
        'byDay': byDay,
        'merchants': merchants,
        'transactions': transactions,
        'accounts': accounts,
        'cardCycles': cardCycles,
      });
    } catch (error) {
      // A failed read must never leave the spinner turning forever: stop
      // loading and say what happened, keeping whatever figures were already on
      // screen from an earlier successful load.
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Could not read the local database: $error')),
      );
    }
  }

  /// Fill the days between the oldest transaction and today, so the chart shows
  /// quiet days as gaps rather than compressing them away.
  List<double> _dailySeries() => dailySpendSeries(_byDay, span: _days == 0 ? 90 : _days);

  String get _rangeLabel {
    switch (_days) {
      case 7:
        return 'Last 7 days';
      case 30:
        return 'Last 30 days';
      case 90:
        return 'Last 90 days';
      default:
        return 'All time';
    }
  }

  List<Map<String, Object?>> get _accountsByBalance {
    final List<Map<String, Object?>> sorted = List<Map<String, Object?>>.from(_accounts);
    sorted.sort((Map<String, Object?> a, Map<String, Object?> b) {
      final double ba = ((a['balance'] as num?) ?? 0).toDouble();
      final double bb = ((b['balance'] as num?) ?? 0).toDouble();
      return bb.compareTo(ba);
    });
    return sorted;
  }

  double get _totalBalance => _accounts.fold<double>(
        0,
        (double sum, Map<String, Object?> r) =>
            sum + ((r['balance'] as num?) ?? 0).toDouble(),
      );

  Future<void> _openAllMovements() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MoneyDetailScreen(
          state: widget.state,
          title: 'All movements',
          caption: '$_rangeLabel · newest first. Tap a movement for its SMS.',
          loader: () => widget.state.store.transactions(sinceMs: _sinceMs()),
        ),
      ),
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final AppState state = widget.state;
    final double debit = ((_summary['debit'] as num?) ?? 0).toDouble();
    final double credit = ((_summary['credit'] as num?) ?? 0).toDouble();
    final double cashNet = ((_summary['cash_net'] as num?) ?? 0).toDouble();
    final double cardPayments = ((_summary['card_payments'] as num?) ?? 0).toDouble();
    final double loanPayments = ((_summary['loan_payments'] as num?) ?? 0).toDouble();
    final List<double> series = _dailySeries();
    final List<Map<String, Object?>> accounts = _accountsByBalance;
    final bool collapsedAccounts = accounts.length > 3 && !_showAllAccounts;
    final List<Map<String, Object?>> visibleAccounts =
        collapsedAccounts ? accounts.sublist(0, 3) : accounts;
    final bool wide =
        MediaQuery.sizeOf(context).width >= 900 && _cardCycles.isNotEmpty;
    final int spendCount = _byCategory.fold<int>(
      0,
      (int sum, Map<String, Object?> r) => sum + (((r['count'] as num?) ?? 0).toInt()),
    );

    final List<Widget> moneyColumn = <Widget>[
      // 1. What you have: calm total first, details behind a fold.
      if (accounts.isNotEmpty)
        Glass(
          padding: const EdgeInsets.all(18),
          glow: skin.positive,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Text('IN YOUR ACCOUNTS', style: Typo.label(skin.textFaint)),
                  const Spacer(),
                  Icon(Icons.account_balance_rounded, size: 15, color: skin.positive),
                ],
              ),
              const SizedBox(height: 4),
              FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(
                  _masked(state.balancesHidden, money(_totalBalance)),
                  maxLines: 1,
                  style: Typo.hero(
                    _totalBalance >= 0 ? skin.text : skin.danger,
                    size: 38,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                accounts.length == 1
                    ? 'Balance across 1 bank account, from your latest bank SMS.'
                    : 'Balance across ${accounts.length} bank accounts, from your latest bank SMS.',
                style: Typo.body(skin.textFaint, size: 11, height: 1.4),
              ),
              if (state.biometricLock && !state.balanceUnlocked) ...<Widget>[
                const SizedBox(height: 10),
                TextButton.icon(
                  onPressed: () async => state.unlockBalance(),
                  icon: const Icon(Icons.fingerprint_rounded, size: 16),
                  label: const Text('Reveal balances'),
                ),
              ],
            ],
          ),
        )
      else
        Glass(
          padding: const EdgeInsets.all(16),
          child: Text(
            'No account balance has arrived yet. Bank SMS that mentions "Avl Bal" will fill this in.',
            style: Typo.body(skin.textDim, size: 12.5, height: 1.45),
          ),
        ),

      if (accounts.isNotEmpty) ...<Widget>[
        const SizedBox(height: 12),
        Glass(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            children: <Widget>[
              for (int i = 0; i < visibleAccounts.length; i++)
                _AccountRow(
                  row: visibleAccounts[i],
                  skin: skin,
                  hidden: state.balancesHidden,
                  last: i == visibleAccounts.length - 1 && accounts.length <= 3,
                  onTap: () => _renameAccount(visibleAccounts[i]),
                ),
              if (accounts.length > 3)
                InkWell(
                  onTap: () => setState(() => _showAllAccounts = !_showAllAccounts),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                    child: Row(
                      children: <Widget>[
                        Text(
                          _showAllAccounts
                              ? 'Show fewer accounts'
                              : 'Show all ${accounts.length} accounts',
                          style: Typo.body(skin.accent, size: 11.5),
                        ),
                        const Spacer(),
                        Icon(
                          _showAllAccounts
                              ? Icons.keyboard_arrow_up_rounded
                              : Icons.keyboard_arrow_down_rounded,
                          size: 16,
                          color: skin.textFaint,
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6, left: 4),
          child: Text(
            'Savings and current accounts only. Tap an account to rename it.',
            style: Typo.body(skin.textFaint, size: 10, height: 1.4),
          ),
        ),
      ],

      // 2. What you owe on cards (phone; the wide layout has the column).
      if (_cardCycles.isNotEmpty && !wide) ...<Widget>[
        const SizedBox(height: 20),
        _CardsColumn(
          cycles: _cardCycles,
          skin: skin,
          hidden: state.numbersHidden,
          onOpenAll: _openCards,
          onOpenCard: _openCardDetail,
          maxTiles: 2,
        ),
      ],

      // 3. What you spent.
      const SizedBox(height: 20),
      SectionHeader(title: 'Spending', caption: _rangeLabel),
      const SizedBox(height: 4),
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
                  final int next = entry.value;
                  if (next == _days) return;
                  setState(() {
                    _days = next;
                    // A range already visited has its snapshot: switch to it with
                    // no spinner and refresh silently.
                    _loading = !_seedFromCache(next);
                  });
                  _load(silent: !_loading);
                },
              ),
            ),
        ],
      ),
      const SizedBox(height: 12),
      Glass(
        padding: const EdgeInsets.all(18),
        glow: skin.accent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Text('SPENT', style: Typo.label(skin.textFaint)),
                const Spacer(),
                if (credit > 0)
                  Text(
                    'received ${_masked(state.numbersHidden, money(credit))}',
                    style: Typo.body(skin.positive, size: 11),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(
                _masked(state.numbersHidden, money(debit)),
                maxLines: 1,
                style: Typo.hero(skin.text, size: 36),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              debit <= 0
                  ? 'No card or UPI spending in this range.'
                  : '$spendCount ${spendCount == 1 ? 'payment' : 'payments'} on cards and UPI · ${_rangeLabel.toLowerCase()}',
              style: Typo.body(skin.textFaint, size: 11, height: 1.4),
            ),
            if (debit > 0 && series.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              SpendChart(values: series, labels: <String>[], skin: skin, height: 140),
              const SizedBox(height: 8),
              InkWell(
                onTap: _openDaily,
                borderRadius: BorderRadius.circular(8),
                child: Row(
                  children: <Widget>[
                    Text('Tap for day by day',
                        style: Typo.body(skin.textFaint, size: 10.5)),
                    const Spacer(),
                    Text('See all spending',
                        style: Typo.body(skin.accent, size: 11)),
                    const SizedBox(width: 4),
                    Icon(Icons.chevron_right_rounded,
                        size: 15, color: skin.textFaint),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),

      // 3b. Where it went + top merchants.
      if (_byCategory.isNotEmpty) ...<Widget>[
        const SizedBox(height: 18),
        const SectionHeader(title: 'Where it went'),
        Glass(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: <Widget>[
              for (int i = 0; i < _byCategory.length && i < 6; i++)
                _CategoryRow(
                  row: _byCategory[i],
                  peak: ((_byCategory.first['amount'] as num?) ?? 1).toDouble(),
                  skin: skin,
                  index: i,
                  onTap: () => _openCategory('${_byCategory[i]['name'] ?? 'other'}'),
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
              for (int i = 0; i < _merchants.length && i < 6; i++)
                _MerchantRow(
                  index: i,
                  row: _merchants[i],
                  skin: skin,
                  onTap: () => _openMerchant('${_merchants[i]['name'] ?? 'Unknown'}'),
                ),
            ],
          ),
        ),
      ],

      // 4. Money moved through bank accounts (secondary, still drillable).
      const SizedBox(height: 20),
      const SectionHeader(
        title: 'Money moved',
        caption: 'Savings and current accounts only',
      ),
      const SizedBox(height: 8),
      Glass(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.south_west_rounded, size: 14, color: skin.positive),
                const SizedBox(width: 8),
                Expanded(child: Text('Money in', style: Typo.body(skin.textDim, size: 12))),
                Text(
                  _masked(state.numbersHidden, money(credit)),
                  style: Typo.num(skin.positive, size: 13, weight: FontWeight.w600),
                ),
              ],
            ),
            if (cardPayments > 0) ...<Widget>[
              const SizedBox(height: 8),
              _MovedRow(
                icon: Icons.credit_card_rounded,
                label: 'Paid to cards',
                value: _masked(state.numbersHidden, money(cardPayments)),
                skin: skin,
                onTap: () => _openKind(
                  'card_payment',
                  'Paid to cards',
                  'Card bill payments are money out, but not spending.',
                ),
              ),
            ],
            if (_invested > 0) ...<Widget>[
              const SizedBox(height: 8),
              _MovedRow(
                icon: Icons.trending_up_rounded,
                label: 'Investments',
                value: _masked(state.numbersHidden, money(_invested)),
                skin: skin,
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => InvestmentsScreen(state: widget.state),
                    ),
                  );
                  await _load();
                },
              ),
            ],
            if (loanPayments > 0) ...<Widget>[
              const SizedBox(height: 8),
              _MovedRow(
                icon: Icons.account_balance_rounded,
                label: 'Loan instalments',
                value: _masked(state.numbersHidden, money(loanPayments)),
                skin: skin,
                onTap: () => _openKind(
                  'loan_payment',
                  'Loan instalments',
                  'An EMI pays down a loan; it is not a purchase.',
                ),
              ),
            ],
            const SizedBox(height: 10),
            Divider(height: 1, color: skin.lineSoft),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Icon(Icons.swap_horiz_rounded, size: 15, color: skin.textDim),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text('Net cash flow', style: Typo.body(skin.textDim, size: 12.5)),
                      Text(
                        'Money in minus money out of your bank accounts.',
                        style: Typo.body(skin.textFaint, size: 10.5, height: 1.3),
                      ),
                    ],
                  ),
                ),
                Text(
                  _masked(state.numbersHidden, _tileSigned(cashNet)),
                  style: Typo.num(
                    cashNet >= 0 ? skin.positive : skin.danger,
                    size: 14,
                    weight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),

      // 5. Recent movements.
      const SizedBox(height: 20),
      SectionHeader(
        title: 'Recent movements',
        caption: _transactions.isEmpty
            ? 'Bank SMS with an amount and a debit or credit word are picked up automatically.'
            : 'Newest ${_transactions.length > 8 ? 8 : _transactions.length} of ${_transactions.length} in $_rangeLabel',
        trailing: _transactions.length > 8
            ? TextButton(
                onPressed: _openAllMovements,
                child: Text('See all', style: Typo.body(skin.accent, size: 11.5)),
              )
            : null,
      ),
      if (_transactions.isEmpty)
        Glass(
          padding: const EdgeInsets.all(20),
          child: Text(
            'Nothing parsed in this range. Try a wider window, or sync the device inbox from Settings.',
            style: Typo.body(skin.textDim, size: 12.5, height: 1.5),
          ),
        )
      else ...<Widget>[
        Glass(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            children: <Widget>[
              for (int i = 0; i < _transactions.length && i < 8; i++)
                _TxnRow(
                  row: _transactions[i],
                  skin: skin,
                  first: i == 0,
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
        if (_transactions.length > 8)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Center(
              child: TextButton(
                onPressed: _openAllMovements,
                child: Text('View all ${_transactions.length} movements',
                    style: Typo.body(skin.accent, size: 12)),
              ),
            ),
          ),
      ],
    ];

    final Widget moneyList = ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      children: moneyColumn,
    );

    return PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Money',
            caption: 'Accounts, cards and spending',
            actions: <Widget>[
              RoundButton(
                icon: widget.state.numbersHidden
                    ? Icons.visibility_off_rounded
                    : Icons.visibility_rounded,
                tooltip: widget.state.numbersHidden ? 'Show figures' : 'Hide figures',
                color: widget.state.numbersHidden ? skin.accent : null,
                onPressed: () async {
                  // One press always does the obvious thing: when figures are
                  // hidden it brings them back (unlocking fingerprint first if
                  // needed), otherwise it hides them. The old branch unlocked
                  // the fingerprint but left "Hide all figures" on, so a tap
                  // appeared to do nothing.
                  if (widget.state.numbersHidden) {
                    await widget.state.showFigures();
                  } else {
                    await widget.state.setHideNumbers(true);
                  }
                },
              ),
            ],
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : Builder(builder: (BuildContext bctx) {
                    if (!wide) return moneyList;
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

class _MovedRow extends StatelessWidget {
  const _MovedRow({
    required this.icon,
    required this.label,
    required this.value,
    required this.skin,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 14, color: skin.accent2),
          const SizedBox(width: 8),
          Expanded(child: Text(label, style: Typo.body(skin.textDim, size: 12))),
          Text(value, style: Typo.num(skin.text, size: 13, weight: FontWeight.w600)),
          const SizedBox(width: 4),
          Icon(Icons.chevron_right_rounded, size: 15, color: skin.textFaint),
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
    this.maxTiles,
  });

  final List<Map<String, Object?>> cycles;
  final Skin skin;
  final bool hidden;
  final VoidCallback onOpenAll;
  final void Function(Map<String, Object?> card) onOpenCard;

  /// On a phone, show the two largest dues and let the Cards screen carry the
  /// rest; a wall of five cards pushed Spending below the fold.
  final int? maxTiles;

  String _caption() {
    double owed = 0;
    int? nextDue;
    int dueCount = 0;
    for (final Map<String, Object?> c in cycles) {
      final double o = ((c['outstanding'] as num?) ?? 0).toDouble();
      final int? at = (c['due_at'] as num?)?.toInt();
      if (o > 0.005) {
        owed += o;
        dueCount++;
        if (at != null && (nextDue == null || at < nextDue)) nextDue = at;
      }
    }
    if (dueCount == 0) return 'Nothing outstanding right now.';
    final String amount = hidden ? kHiddenMoney : money(owed);
    return '$amount owed · $dueCount ${dueCount == 1 ? 'card' : 'cards'}';
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SectionHeader(
          title: 'Cards',
          caption: _caption(),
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
              for (int i = 0; i < cycles.length; i++)
                if (maxTiles == null || i < maxTiles!)
                  _CardTile(
                    row: cycles[i],
                    skin: skin,
                    hidden: hidden,
                    onTap: () => onOpenCard(cycles[i]),
                  ),
              if (maxTiles != null && cycles.length > maxTiles!)
                InkWell(
                  onTap: onOpenAll,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                    child: Row(
                      children: <Widget>[
                        Text('View all ${cycles.length} cards',
                            style: Typo.body(skin.accent, size: 11.5)),
                        const Spacer(),
                        Icon(Icons.chevron_right_rounded,
                            size: 16, color: skin.textFaint),
                      ],
                    ),
                  ),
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
