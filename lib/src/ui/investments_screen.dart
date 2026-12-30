/// Investment orders parsed from SIP / mutual-fund / stock SMS, with the
/// source message one tap away.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart' show MessageDetailScreen;
import 'shell.dart';

class InvestmentsScreen extends StatefulWidget {
  const InvestmentsScreen({super.key, required this.state});
  final AppState state;

  @override
  State<InvestmentsScreen> createState() => _InvestmentsScreenState();
}

class _InvestmentsScreenState extends State<InvestmentsScreen> {
  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows =
        await widget.state.store.investmentOrders();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _loading = false;
    });
  }

  Future<void> _openSource(Map<String, Object?> row) async {
    final int id = ((row['message_id'] as num?) ?? 0).toInt();
    final Map<String, Object?>? message =
        await widget.state.store.liveMessage(id);
    if (!mounted) return;
    if (message == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That message is no longer in SMSGrid.')),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MessageDetailScreen(
          state: widget.state,
          message: message,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final bool hidden = widget.state.numbersHidden;
    double totalInvested = 0;
    double totalRedeemed = 0;
    for (final Map<String, Object?> r in _rows) {
      final double amount = ((r['amount'] as num?) ?? 0).toDouble();
      if ('${r['action'] ?? 'buy'}' == 'redeem') {
        totalRedeemed += amount;
      } else {
        totalInvested += amount;
      }
    }
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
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
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Investments',
                              style: Typo.title(skin.text, size: 18)),
                          Text('SIPs, mutual funds and stock orders found in SMS',
                              style: Typo.body(skin.textFaint, size: 11.5)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _rows.isEmpty
                        ? const EmptyState(
                            icon: Icons.trending_up_rounded,
                            title: 'No investment orders yet',
                            message: 'When a SIP, mutual-fund or stock alert arrives, its amount, units and NAV are listed here.',
                          )
                        : ListView(
                            padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
                            children: <Widget>[
                              Row(
                                children: <Widget>[
                                  Expanded(
                                    child: Glass(
                                      padding: const EdgeInsets.all(14),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text('INVESTED',
                                              style: Typo.label(skin.textFaint, size: 9.5)),
                                          const SizedBox(height: 4),
                                          Text(
                                            hidden
                                                ? kHiddenMoney
                                                : money(totalInvested),
                                            style: Typo.num(skin.text, size: 17,
                                                weight: FontWeight.w700),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Glass(
                                      padding: const EdgeInsets.all(14),
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text('REDEEMED',
                                              style: Typo.label(skin.textFaint, size: 9.5)),
                                          const SizedBox(height: 4),
                                          Text(
                                            hidden
                                                ? kHiddenMoney
                                                : money(totalRedeemed),
                                            style: Typo.num(skin.textDim, size: 17,
                                                weight: FontWeight.w700),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 14),
                              for (final Map<String, Object?> r in _rows)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 10),
                                  child: Glass(
                                    radius: 16,
                                    padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
                                    onTap: () => _openSource(r),
                                    child: Row(
                                      children: <Widget>[
                                        Container(
                                          width: 34,
                                          height: 34,
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(10),
                                            color: skin.accent.withValues(alpha: 0.12),
                                          ),
                                          child: Icon(
                                            '${r['action'] ?? 'buy'}' == 'redeem'
                                                ? Icons.south_west_rounded
                                                : Icons.trending_up_rounded,
                                            size: 17,
                                            color: skin.accent,
                                          ),
                                        ),
                                        const SizedBox(width: 11),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: <Widget>[
                                              Text(
                                                '${r['name'] ?? 'Investment'}',
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: Typo.body(skin.text, size: 13.5,
                                                    weight: FontWeight.w600),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                <String>[
                                                  r['kind'] == 'sip' ? 'SIP' : r['kind'] == 'stock' ? 'Stock' : 'Mutual fund',
                                                  '${r['action'] ?? 'buy'}' == 'redeem'
                                                      ? 'Redeemed'
                                                      : 'Invested',
                                                  if (r['units'] != null)
                                                    '${(r['units'] as num).toStringAsFixed((r['units'] as num) == (r['units'] as num).roundToDouble() ? 0 : 3)} units',
                                                  if (r['nav'] != null)
                                                    'NAV ${money((r['nav'] as num).toDouble(), forcePaise: true)}',
                                                ].join(' · '),
                                                style: Typo.body(skin.textFaint,
                                                    size: 11, height: 1.35),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                absoluteTime(
                                                  ((r['received_at'] as num?) ??
                                                          (r['created_at'] as num?) ??
                                                          0)
                                                      .toInt(),
                                                ),
                                                style: Typo.body(skin.textFaint, size: 10.5),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 8),
                                        Text(
                                          hidden
                                              ? kHiddenMoney
                                              : money((r['amount'] as num?)?.toDouble() ?? 0),
                                          style: Typo.num(
                                            '${r['action'] ?? 'buy'}' == 'redeem'
                                                ? skin.textDim
                                                : skin.text,
                                            size: 14,
                                            weight: FontWeight.w700,
                                          ),
                                        ),
                                      ],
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
}
