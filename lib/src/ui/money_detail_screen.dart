/// The rows behind a total.
///
/// A sum you cannot open is a sum you have to trust. "Paid to cards ₹4,02,280"
/// becomes arguable the moment you can see which payments made it, and that is
/// how a wrong parse gets noticed at all.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart';
import 'shell.dart';
import 'transaction_edit_sheet.dart';

class MoneyDetailScreen extends StatefulWidget {
  const MoneyDetailScreen({
    super.key,
    required this.state,
    required this.title,
    required this.caption,
    required this.loader,
    this.totals,
  });

  final AppState state;
  final String title;
  final String caption;

  /// Loads the rows. Passed in so one screen serves every total.
  final Future<List<Map<String, Object?>>> Function() loader;

  /// The real count and total for the window, from the same aggregate the tile
  /// above reads — when the list is capped, the header must not present what it
  /// rendered as the whole. Absent for a total that is not capped.
  final Future<({int count, double total})> Function()? totals;

  @override
  State<MoneyDetailScreen> createState() => _MoneyDetailScreenState();
}

class _MoneyDetailScreenState extends State<MoneyDetailScreen> {
  Future<void> _openMessage(BuildContext context, Map<String, Object?> row) async {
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

  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  ({int count, double total})? _totals;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.loader();
    final ({int count, double total})? totals = await widget.totals?.call();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _totals = totals;
      _loading = false;
    });
  }

  /// What the header says above the list.
  ///
  /// Two numbers used to contradict each other here: the tile read the whole
  /// window and the header summed the rows it had drawn, so 450 payments showed as
  /// "400 entries · ₹2,00,000 total" under "₹2,25,000". With [totals] the count and
  /// the money are the window's own, and the sentence says plainly that the list
  /// below is the newest slice of it.
  String get _header {
    final ({int count, double total})? totals = _totals;
    if (totals == null) {
      final double shown = _rows.fold<double>(
        0,
        (double sum, Map<String, Object?> r) =>
            sum + (((r['amount'] as num?) ?? 0).toDouble()),
      );
      return '${_rows.length} ${_rows.length == 1 ? 'entry' : 'entries'} · '
          '${money(shown)} total';
    }
    final String all = '${totals.count} ${totals.count == 1 ? 'entry' : 'entries'} · '
        '${money(totals.total)} total';
    if (_rows.length >= totals.count) return all;
    return '${money(totals.total)} total across ${totals.count} entries · '
        'showing the newest ${_rows.length}';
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
                      child: Text(widget.title,
                          style: Typo.title(skin.text, size: 17)),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                child: Text(
                  _loading ? widget.caption : _header,
                  style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _rows.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.all(28),
                              child: Text(
                                'Nothing recorded here yet.',
                                textAlign: TextAlign.center,
                                style: Typo.body(skin.textFaint, size: 12.5),
                              ),
                            ),
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
                            itemCount: _rows.length,
                            separatorBuilder: (BuildContext _, int _) =>
                                const SizedBox(height: 8),
                            itemBuilder: (BuildContext context, int i) {
                              final Map<String, Object?> r = _rows[i];
                              final double amount =
                                  ((r['amount'] as num?) ?? 0).toDouble();
                              final int at =
                                  ((r['occurred_at'] as num?) ?? 0).toInt();
                              final String? merchant = r['merchant'] as String?;
                              final String? account = r['account'] as String?;
                              final String? sender = r['sender'] as String?;
                              final double? limit =
                                  (r['available_limit'] as num?)?.toDouble();
                              final double? balance =
                                  (r['balance'] as num?)?.toDouble();

                              final List<String> bits = <String>[
                                if (account != null && account.isNotEmpty) account,
                                if (merchant != null && merchant.isNotEmpty) merchant,
                                if (sender != null && sender.isNotEmpty) sender,
                                if (limit != null) '${money(limit)} limit left',
                                if (balance != null) '${money(balance)} balance',
                              ];

                              final int? messageId =
                                  (r['message_id_ref'] as num?)?.toInt();
                              return Glass(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 14, vertical: 11),
                                // A number you cannot trace is a number you have to
                                // trust. Tapping the row opens the SMS behind it.
                                onTap: messageId == null
                                    ? null
                                    : () => _openMessage(context, r),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Icon(
                                      messageId == null
                                          ? Icons.circle
                                          : Icons.chevron_right_rounded,
                                      size: messageId == null ? 8 : 15,
                                      color: skin.accent2,
                                    ),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            money(amount),
                                            style: Typo.num(skin.text, size: 14,
                                                weight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            bits.isEmpty
                                                ? dayLabel(at)
                                                : '${dayLabel(at)} · ${bits.join(' · ')}',
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: Typo.body(skin.textFaint,
                                                size: 10.5, height: 1.4),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (r['card_id'] == null &&
                                        r['id'] != null &&
                                        r['kind'] != 'card_payment')
                                      IconButton(
                                        tooltip: 'Edit transaction',
                                        visualDensity: VisualDensity.compact,
                                        icon: Icon(Icons.edit_outlined,
                                            size: 15, color: skin.textFaint),
                                        onPressed: () async {
                                          await showTransactionEditSheet(
                                            context: context,
                                            state: widget.state,
                                            row: r,
                                            onChanged: _load,
                                          );
                                        },
                                      ),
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
