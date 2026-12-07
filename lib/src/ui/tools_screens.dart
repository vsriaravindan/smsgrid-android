/// Codes, Money, Reminders and Tracking — the four tool screens.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';

// ---------------------------------------------------------------------------
// Codes
// ---------------------------------------------------------------------------

class CodesScreen extends StatefulWidget {
  const CodesScreen({super.key, required this.state});
  final AppState state;

  @override
  State<CodesScreen> createState() => _CodesScreenState();
}

class _CodesScreenState extends State<CodesScreen> {
  List<Map<String, Object?>> _codes = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store.activeCodes(
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (!mounted) return;
    setState(() {
      _codes = rows;
      _loading = false;
    });
  }

  Future<void> _copy(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Copied $code'), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Codes')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _codes.isEmpty
              ? EmptyState(
                  icon: Icons.password_rounded,
                  title: 'No active codes',
                  message: 'One-time codes appear here with a countdown while they are still valid. Expired codes are dropped automatically.',
                  action: FilledButton.tonal(
                    onPressed: () async {
                      await widget.state.syncInbox();
                      await _load();
                    },
                    child: const Text('Check for new messages'),
                  ),
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.builder(
                    padding: const EdgeInsets.all(14),
                    itemCount: _codes.length,
                    itemBuilder: (BuildContext context, int index) {
                      final Map<String, Object?> code = _codes[index];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: _CodeCard(
                          code: code,
                          onTap: () => _copy(code['code']! as String),
                          onUsed: () async {
                            await widget.state.store.markCodeUsed(code['id']! as int);
                            await _load();
                          },
                        ),
                      );
                    },
                  ),
                ),
    );
  }
}

class _CodeCard extends StatelessWidget {
  const _CodeCard({required this.code, required this.onTap, required this.onUsed});

  final Map<String, Object?> code;
  final VoidCallback onTap;
  final VoidCallback onUsed;

  @override
  Widget build(BuildContext context) {
    final String value = (code['code'] as String?) ?? '';
    final String purpose = (code['purpose'] as String?) ?? 'otp';
    final int? expiresAt = code['expires_at'] as int?;
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int remaining = expiresAt == null ? 0 : expiresAt - now;
    final bool expired = remaining <= 0;
    final double progress = expiresAt == null
        ? 0
        : (remaining / (10 * 60 * 1000)).clamp(0.0, 1.0);

    return Card(
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: kAccent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      purpose.toUpperCase(),
                      style: const TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: kAccent,
                        letterSpacing: 0.4,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (!expired)
                    Text(
                      _countdown(remaining),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                      ),
                    )
                  else
                    const Text('Expired', style: TextStyle(fontSize: 12, color: Colors.grey)),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 4,
                  fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
                ),
              ),
              if (!expired) ...<Widget>[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(3),
                  child: LinearProgressIndicator(
                    value: progress,
                    minHeight: 4,
                    backgroundColor: kAccent.withValues(alpha: 0.12),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Text(
                    expiresAt == null ? 'Tap to copy' : 'Tap to copy · ${absoluteTime(expiresAt)}',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white38
                          : Colors.black38,
                    ),
                  ),
                  const Spacer(),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                    onPressed: onUsed,
                    child: const Text('Mark used', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _countdown(int ms) {
    if (ms <= 0) return 'Expired';
    final int totalSeconds = (ms / 1000).floor();
    final int minutes = totalSeconds ~/ 60;
    final int seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')} left';
  }
}

// ---------------------------------------------------------------------------
// Money
// ---------------------------------------------------------------------------

class MoneyScreen extends StatefulWidget {
  const MoneyScreen({super.key, required this.state});
  final AppState state;

  @override
  State<MoneyScreen> createState() => _MoneyScreenState();
}

class _MoneyScreenState extends State<MoneyScreen> {
  int _days = 30;
  Map<String, Object?> _summary = <String, Object?>{};
  List<Map<String, Object?>> _merchants = <Map<String, Object?>>[];
  List<Map<String, Object?>> _transactions = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    final int? since = _days == 0
        ? null
        : DateTime.now()
            .subtract(Duration(days: _days))
            .millisecondsSinceEpoch;
    final Map<String, Object?> summary = await widget.state.store.ledgerSummary(sinceMs: since);
    final List<Map<String, Object?>> merchants =
        await widget.state.store.merchantSpend(sinceMs: since);
    final List<Map<String, Object?>> transactions =
        await widget.state.store.transactions(sinceMs: since);
    if (!mounted) return;
    setState(() {
      _summary = summary;
      _merchants = merchants;
      _transactions = transactions;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final double debit = ((_summary['debit'] as num?) ?? 0).toDouble();
    final double credit = ((_summary['credit'] as num?) ?? 0).toDouble();
    final double net = ((_summary['net'] as num?) ?? 0).toDouble();
    final int count = ((_summary['count'] as int?) ?? 0);

    return Scaffold(
      appBar: AppBar(title: const Text('Money')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(14),
              children: <Widget>[
                Wrap(
                  spacing: 6,
                  children: <Widget>[
                    for (final MapEntry<String, int> e in <String, int>{
                      '7d': 7,
                      '30d': 30,
                      '90d': 90,
                      'All': 0,
                    }.entries)
                      ChoiceChip(
                        label: Text(e.key),
                        selected: _days == e.value,
                        onSelected: (_) {
                          setState(() => _days = e.value);
                          _load();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  children: <Widget>[
                    Expanded(child: _Kpi(label: 'Spent', value: money(debit), note: '$count transactions')),
                    const SizedBox(width: 10),
                    Expanded(
                      child: _Kpi(
                        label: 'Received',
                        value: money(credit),
                        note: 'credits in',
                        color: const Color(0xFF1E9E6A),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _Kpi(
                  label: 'Net',
                  value: signedMoney(net),
                  note: net >= 0 ? 'more in than out' : 'more out than in',
                  color: net >= 0 ? const Color(0xFF1E9E6A) : null,
                ),
                const SizedBox(height: 18),
                if (_merchants.isNotEmpty) ...<Widget>[
                  const _SectionTitle('Top merchants by spend'),
                  Card(
                    child: Column(
                      children: <Widget>[
                        for (int i = 0; i < _merchants.length; i++) ...<Widget>[
                          if (i > 0) const Divider(height: 1, indent: 44),
                          ListTile(
                            dense: true,
                            leading: SizedBox(
                              width: 22,
                              child: Text(
                                '${i + 1}',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: Theme.of(context).brightness == Brightness.dark
                                      ? Colors.white38
                                      : Colors.black38,
                                ),
                              ),
                            ),
                            title: Text(
                              '${_merchants[i]['name']}',
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                            ),
                            trailing: Text(
                              money((_merchants[i]['amount'] as num?) ?? 0),
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 18),
                ],
                const _SectionTitle('Transactions'),
                if (_transactions.isEmpty)
                  const Card(
                    child: Padding(
                      padding: EdgeInsets.all(20),
                      child: Text(
                        'No transactions parsed in this range. Bank SMS with an amount and a debit or credit word are picked up automatically.',
                        style: TextStyle(fontSize: 13, height: 1.45),
                      ),
                    ),
                  )
                else
                  Card(
                    child: Column(
                      children: <Widget>[
                        for (int i = 0; i < _transactions.length && i < 100; i++) ...<Widget>[
                          if (i > 0) const Divider(height: 1),
                          _TxnRow(txn: _transactions[i]),
                        ],
                      ],
                    ),
                  ),
              ],
            ),
    );
  }
}

class _TxnRow extends StatelessWidget {
  const _TxnRow({required this.txn});
  final Map<String, Object?> txn;

  @override
  Widget build(BuildContext context) {
    final bool credit = (txn['direction'] as String?) == 'credit';
    final double amount = ((txn['amount'] as num?) ?? 0).toDouble();
    final int occurred = ((txn['occurred_at'] as num?) ?? 0).toInt();
    final String merchant = (txn['merchant'] as String?)?.trim().isNotEmpty == true
        ? (txn['merchant'] as String)
        : (credit ? 'Credit' : 'Debit');

    return ListTile(
      dense: true,
      title: Text(merchant, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
      subtitle: Text(
        '${dayLabel(occurred)} · ${txn['category'] ?? 'other'}',
        style: const TextStyle(fontSize: 11.5),
      ),
      trailing: Text(
        '${credit ? '+' : '−'}${money(amount.abs())}',
        style: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: credit ? const Color(0xFF1E9E6A) : null,
          fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _Kpi extends StatelessWidget {
  const _Kpi({required this.label, required this.value, required this.note, this.color});

  final String label;
  final String value;
  final String note;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: Theme.of(context).brightness == Brightness.dark
                    ? Colors.white54
                    : const Color(0xFF5C6270),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              value,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w700,
                letterSpacing: -0.5,
                color: color,
                fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 2),
            Text(
              note,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).brightness == Brightness.dark
                    ? Colors.white38
                    : Colors.black38,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Reminders
// ---------------------------------------------------------------------------

class RemindersScreen extends StatefulWidget {
  const RemindersScreen({super.key, required this.state});
  final AppState state;

  @override
  State<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends State<RemindersScreen> {
  List<Map<String, Object?>> _items = <Map<String, Object?>>[];
  bool _loading = true;
  bool _showDone = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows =
        await widget.state.store.reminders(pendingOnly: !_showDone);
    if (!mounted) return;
    setState(() {
      _items = rows;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Reminders'),
        actions: <Widget>[
          TextButton(
            onPressed: () {
              setState(() => _showDone = !_showDone);
              _load();
            },
            child: Text(_showDone ? 'Pending only' : 'Show done'),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const EmptyState(
                  icon: Icons.notifications_none_rounded,
                  title: 'Nothing due',
                  message: 'Bills, tickets and appointments found in your messages show up here with their due date.',
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.builder(
                    padding: const EdgeInsets.all(14),
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int index) {
                      final Map<String, Object?> r = _items[index];
                      final int? due = r['due_at'] as int?;
                      final bool overdue = due != null &&
                          due < DateTime.now().millisecondsSinceEpoch &&
                          (r['status'] as String?) == 'pending';
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Card(
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    Icon(
                                      _iconFor((r['kind'] as String?) ?? 'custom'),
                                      size: 16,
                                      color: overdue ? const Color(0xFFE05252) : kAccent,
                                    ),
                                    const SizedBox(width: 7),
                                    Expanded(
                                      child: Text(
                                        '${r['title'] ?? 'Reminder'}',
                                        style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 6, vertical: 1),
                                      decoration: BoxDecoration(
                                        color: (r['kind'] ?? 'custom').toString() == 'bill'
                                            ? const Color(0xFF1E9E6A).withValues(alpha: 0.12)
                                            : kAccent.withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        '${r['kind']}',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.w600,
                                          color: (r['kind'] ?? '') == 'bill'
                                              ? const Color(0xFF1E9E6A)
                                              : kAccent,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (due != null) ...<Widget>[
                                  const SizedBox(height: 4),
                                  Padding(
                                    padding: const EdgeInsets.only(left: 23),
                                    child: Text(
                                      overdue
                                          ? 'Overdue · ${absoluteTime(due)}'
                                          : '${absoluteTime(due)} · ${relativeTime(due)}',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: overdue
                                            ? const Color(0xFFE05252)
                                            : (Theme.of(context).brightness == Brightness.dark
                                                ? Colors.white38
                                                : Colors.black38),
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 2),
                                Row(
                                  children: <Widget>[
                                    TextButton(
                                      style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact),
                                      onPressed: () async {
                                        await widget.state.store
                                            .setReminderStatus(r['id']! as int, 'done');
                                        await _load();
                                      },
                                      child: const Text('Done', style: TextStyle(fontSize: 12.5)),
                                    ),
                                    TextButton(
                                      style: TextButton.styleFrom(
                                          visualDensity: VisualDensity.compact),
                                      onPressed: () async {
                                        await widget.state.store.snoozeReminder(
                                          r['id']! as int,
                                          DateTime.now()
                                                  .add(const Duration(days: 1))
                                                  .millisecondsSinceEpoch,
                                        );
                                        await _load();
                                      },
                                      child: const Text('+1 day', style: TextStyle(fontSize: 12.5)),
                                    ),
                                  ],
                                ),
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

  IconData _iconFor(String kind) {
    switch (kind) {
      case 'bill':
        return Icons.receipt_long_rounded;
      case 'travel':
        return Icons.connecting_airports_rounded;
      case 'delivery':
        return Icons.local_shipping_rounded;
      case 'appointment':
        return Icons.event_available_rounded;
      default:
        return Icons.notifications_rounded;
    }
  }
}

// ---------------------------------------------------------------------------
// Tracking
// ---------------------------------------------------------------------------

class TrackingScreen extends StatefulWidget {
  const TrackingScreen({super.key, required this.state});
  final AppState state;

  @override
  State<TrackingScreen> createState() => _TrackingScreenState();
}

class _TrackingScreenState extends State<TrackingScreen> {
  List<Map<String, Object?>> _items = <Map<String, Object?>>[];
  bool _loading = true;

  static const List<String> _steps = <String>[
    'ordered',
    'picked_up',
    'in_transit',
    'out_for_delivery',
    'delivered',
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store.deliveries();
    if (!mounted) return;
    setState(() {
      _items = rows;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Tracking')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _items.isEmpty
              ? const EmptyState(
                  icon: Icons.local_shipping_outlined,
                  title: 'No parcels',
                  message: 'Courier messages become parcel cards here, with the status the courier reported.',
                )
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView.builder(
                    padding: const EdgeInsets.all(14),
                    itemCount: _items.length,
                    itemBuilder: (BuildContext context, int index) {
                      final Map<String, Object?> d = _items[index];
                      final String status = (d['status'] as String?) ?? 'in_transit';
                      final int stepIndex = _steps.indexOf(status);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Card(
                          child: Padding(
                            padding: const EdgeInsets.all(14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Row(
                                  children: <Widget>[
                                    Expanded(
                                      child: Text(
                                        (d['merchant'] as String?)?.trim().isNotEmpty == true
                                            ? d['merchant'] as String
                                            : (d['courier'] as String?) ?? 'Parcel',
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 7, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: status == 'delivered'
                                            ? const Color(0xFF1E9E6A).withValues(alpha: 0.13)
                                            : kAccent.withValues(alpha: 0.13),
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Text(
                                        status.replaceAll('_', ' '),
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w600,
                                          color: status == 'delivered'
                                              ? const Color(0xFF1E9E6A)
                                              : kAccent,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                if ((d['tracking_id'] as String?)?.isNotEmpty == true ||
                                    (d['courier'] as String?)?.isNotEmpty == true) ...<Widget>[
                                  const SizedBox(height: 3),
                                  Text(
                                    <String>[
                                      if ((d['courier'] as String?)?.isNotEmpty == true)
                                        d['courier'] as String,
                                      if ((d['tracking_id'] as String?)?.isNotEmpty == true)
                                        d['tracking_id'] as String,
                                    ].join(' · '),
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontFamily: 'monospace',
                                      color: Theme.of(context).brightness == Brightness.dark
                                          ? Colors.white54
                                          : const Color(0xFF5C6270),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 12),
                                Row(
                                  children: <Widget>[
                                    for (int i = 0; i < _steps.length; i++) ...<Widget>[
                                      Container(
                                        width: 8,
                                        height: 8,
                                        decoration: BoxDecoration(
                                          shape: BoxShape.circle,
                                          color: i <= stepIndex
                                              ? (status == 'delivered'
                                                  ? const Color(0xFF1E9E6A)
                                                  : kAccent)
                                              : (Theme.of(context).brightness ==
                                                      Brightness.dark
                                                  ? const Color(0xFF2A3038)
                                                  : const Color(0xFFE2E5EB)),
                                        ),
                                      ),
                                      if (i < _steps.length - 1)
                                        Expanded(
                                          child: Container(
                                            height: 2,
                                            color: i < stepIndex
                                                ? (status == 'delivered'
                                                    ? const Color(0xFF1E9E6A)
                                                    : kAccent)
                                                : (Theme.of(context).brightness ==
                                                        Brightness.dark
                                                    ? const Color(0xFF2A3038)
                                                    : const Color(0xFFE2E5EB)),
                                          ),
                                        ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  _steps.map((String s) => s.replaceAll('_', ' ')).join(' → '),
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: Theme.of(context).brightness == Brightness.dark
                                        ? Colors.white30
                                        : Colors.black38,
                                  ),
                                ),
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

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 2),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
    );
  }
}
