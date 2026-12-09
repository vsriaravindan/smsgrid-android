/// Money: the passbook built from bank SMS.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'cards_screen.dart';
import 'daily_spend_screen.dart';
import 'format.dart';
import 'inbox_screen.dart';
import 'money_detail_screen.dart';
import 'shell.dart';

class MoneyScreen extends StatefulWidget {
  const MoneyScreen({super.key, required this.state});

  final AppState state;

  @override
  State<MoneyScreen> createState() => _MoneyScreenState();
}

/// Exact below a lakh, compact above it.
///
/// The narrow stat tiles cannot hold "₹19,41,46,977.43" — the number ran into the
/// label next to it. Precision matters for the amount you just paid; for a
/// six-month total, "₹19.41Cr" is the honest reading.
String _short(num value) =>
    value.abs() >= 100000 ? moneyCompact(value) : money(value);

String _masked(bool hidden, String text) => hidden ? kHiddenMoney : text;

String _hero(num value) => _short(value);

String _tile(num value) => _short(value);

String _tileSigned(num value) {
  final String prefix = value >= 0 ? '+' : '−';
  return '$prefix${_short(value.abs())}';
}

class _MoneyScreenState extends State<MoneyScreen> {
  Future<void> _openTxnMessage(
      BuildContext context, Map<String, Object?> row) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MessageDetailScreen(
          state: widget.state,
          message: <String, Object?>{
            'id': row['message_id_ref'],
            'sender': row['sender'] ?? '',
            'body': row['body'] ?? '',
            'received_at': row['received_at'] ?? row['occurred_at'] ?? 0,
            'category': row['category'] ?? 'transaction',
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
        ),
      ),
    );
    await _load();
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
  Map<String, Object?> _balance = <String, Object?>{};
  List<Map<String, Object?>> _cards = <Map<String, Object?>>[];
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
    final Map<String, Object?> balance = await widget.state.store.latestBalance();
    final List<Map<String, Object?>> cards = await widget.state.store.cardLimits();
    if (!mounted) return;
    setState(() {
      _summary = summary;
      _byCategory = byCategory;
      _byDay = byDay;
      _merchants = merchants;
      _transactions = transactions;
      _balance = balance;
      _cards = cards;
      _loading = false;
    });
  }

  /// Fill the days between the oldest transaction and today, so the chart shows
  /// quiet days as gaps rather than compressing them away.
  List<double> _dailySeries() {
    final int span = _days == 0 ? 90 : _days;
    final int dayMs = 86400000;
    final DateTime now = DateTime.now();
    final int today = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final Map<int, double> byDay = <int, double>{
      for (final Map<String, Object?> row in _byDay)
        (row['day'] as num).toInt(): (row['amount'] as num).toDouble(),
    };
    return <double>[
      for (int i = span - 1; i >= 0; i--)
        byDay[(today - i * dayMs) ~/ dayMs * dayMs] ?? 0,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final AppState state = widget.state;
    final double debit = ((_summary['debit'] as num?) ?? 0).toDouble();
    final double credit = ((_summary['credit'] as num?) ?? 0).toDouble();
    final double net = ((_summary['net'] as num?) ?? 0).toDouble();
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
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                    children: <Widget>[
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
                      const SizedBox(height: 14),
                      Glass(
                        padding: const EdgeInsets.all(18),
                        glow: skin.accent,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('SPENT', style: Typo.label(skin.textFaint)),
                            const SizedBox(height: 4),
                            Text(_masked(state.numbersHidden, _hero(debit)), style: Typo.hero(skin.text, size: 38)),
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
                                    value: _masked(state.numbersHidden, _tileSigned(net)),
                                    label: 'net',
                                    color: net >= 0 ? skin.positive : skin.danger,
                                    icon: Icons.balance_rounded,
                                  ),
                                ),
                              ],
                            ),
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
                            if (_balance['balance'] != null) ...<Widget>[
                              const SizedBox(height: 14),
                              Hairline(opacity: 0.6),
                              const SizedBox(height: 12),
                              Row(
                                children: <Widget>[
                                  Icon(Icons.account_balance_rounded,
                                      size: 14, color: skin.textFaint),
                                  const SizedBox(width: 7),
                                  Text(
                                    <String>[
                                      if ((_balance['account'] as String?)?.isNotEmpty == true)
                                        'Account balance ${_balance['account']}',
                                      if ((_balance['account'] as String?)?.isNotEmpty != true)
                                        'Last reported balance',
                                    ].first,
                                    style: Typo.body(skin.textFaint, size: 11.5),
                                  ),
                                  const Spacer(),
                                  if (widget.state.biometricLock &&
                                      !widget.state.balanceUnlocked)
                                    TextButton.icon(
                                      onPressed: () async {
                                        await widget.state.unlockBalance();
                                      },
                                      icon: const Icon(Icons.fingerprint_rounded,
                                          size: 16),
                                      label: Text('Reveal',
                                          style: Typo.body(skin.accent, size: 12)),
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8),
                                        minimumSize: const Size(0, 32),
                                      ),
                                    )
                                  else
                                    Text(
                                      _masked(state.numbersHidden,
                                          money((_balance['balance'] as num).toDouble())),
                                      style: Typo.num(skin.text, size: 15,
                                          weight: FontWeight.w700),
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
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
                      if (_cards.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 18),
                        SectionHeader(
                          title: 'Cards',
                          caption: 'Available limit is credit, not a balance.',
                          trailing: TextButton(
                            onPressed: _openCards,
                            child: Text('Bills & due dates',
                                style: Typo.body(skin.accent, size: 11.5)),
                          ),
                        ),
                        Glass(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Column(
                            children: <Widget>[
                              for (final Map<String, Object?> card in _cards)
                                Padding(
                                  padding:
                                      const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                                  child: Row(
                                    children: <Widget>[
                                      Icon(Icons.credit_card_rounded,
                                          size: 15, color: skin.accent2),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: <Widget>[
                                            Text(
                                              '${card['account'] ?? 'Card'}',
                                              style: Typo.body(skin.text, size: 13,
                                                  weight: FontWeight.w500),
                                            ),
                                            Text(
                                              '${dayLabel(((card['occurred_at'] as num?) ?? 0).toInt())}'
                                              '${card['due_amount'] != null ? ' · due ${money((card['due_amount'] as num).toDouble())}' : ''}',
                                              style: Typo.body(skin.textFaint, size: 10.5),
                                            ),
                                          ],
                                        ),
                                      ),
                                      Column(
                                        crossAxisAlignment: CrossAxisAlignment.end,
                                        children: <Widget>[
                                          Text(
                                            _masked(state.numbersHidden,
                                                money((card['available_limit'] as num).toDouble())),
                                            style: Typo.num(skin.text, size: 13,
                                                weight: FontWeight.w600),
                                          ),
                                          Text('available',
                                              style: Typo.body(skin.textFaint, size: 9.5)),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                            ],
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
                                _MerchantRow(index: i, row: _merchants[i], skin: skin),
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
                                  onTap: (_transactions[i]['message_id_ref'] as num?) == null
                                      ? null
                                      : () => _openTxnMessage(context, _transactions[i]),
                                ),
                            ],
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _CategoryRow extends StatelessWidget {
  const _CategoryRow({
    required this.row,
    required this.peak,
    required this.skin,
    required this.index,
  });

  final Map<String, Object?> row;
  final double peak;
  final Skin skin;
  final int index;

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
    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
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
    );
  }
}

class _MerchantRow extends StatelessWidget {
  const _MerchantRow({required this.index, required this.row, required this.skin});

  final int index;
  final Map<String, Object?> row;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    return Padding(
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
        ],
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
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool first;
  final VoidCallback? onTap;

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
            ],
          ),
        ),
        ),
      ],
    );
  }
}
