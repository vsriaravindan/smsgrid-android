/// Edit one parsed money row: category, merchant, kind, or remove it from totals.
///
/// The parser is the first reader of an SMS, not the last word. When it files a
/// Swiggy order under shopping or reads a transfer as spending, the owner can
/// correct the row without editing code — and optionally teach the same category
/// to every future transaction from that merchant.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/money.dart';
import 'design.dart';

const List<String> kSpendCategories = <String>[
  'food',
  'shopping',
  'travel',
  'utilities',
  'entertainment',
  'health',
  'education',
  'fuel',
  'transfer',
  'cash',
  'income',
  'bills',
  'other',
];

String txKindLabel(String wire) {
  switch (wire) {
    case 'spend':
      return 'Spend';
    case 'income':
      return 'Income';
    case 'card_payment':
      return 'Card payment';
    case 'refund':
      return 'Refund';
    case 'transfer':
      return 'Transfer';
    case 'withdrawal':
      return 'Cash withdrawal';
    case 'wallet_topup':
      return 'Wallet top-up';
    case 'loan_payment':
      return 'Loan payment';
    default:
      return wire;
  }
}

Future<void> showTransactionEditSheet({
  required BuildContext context,
  required AppState state,
  required Map<String, Object?> row,
  required Future<void> Function() onChanged,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext ctx) => Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
      ),
      child: _TransactionEditSheet(state: state, row: row, onChanged: onChanged),
    ),
  );
}

class _TransactionEditSheet extends StatefulWidget {
  const _TransactionEditSheet({
    required this.state,
    required this.row,
    required this.onChanged,
  });

  final AppState state;
  final Map<String, Object?> row;
  final Future<void> Function() onChanged;

  @override
  State<_TransactionEditSheet> createState() => _TransactionEditSheetState();
}

class _TransactionEditSheetState extends State<_TransactionEditSheet> {
  late String _category;
  late String _kind;
  late final TextEditingController _merchant;
  bool _learn = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final String c = '${widget.row['category'] ?? 'other'}';
    _category = kSpendCategories.contains(c) ? c : 'other';
    final String k = '${widget.row['kind'] ?? 'spend'}';
    final List<String> kinds = TxKind.values.map((TxKind t) => t.wire).toList();
    _kind = kinds.contains(k) ? k : 'spend';
    _merchant = TextEditingController(text: '${widget.row['merchant'] ?? ''}');
  }

  @override
  void dispose() {
    _merchant.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final int? id = (widget.row['id'] as num?)?.toInt();
    if (id == null || _saving) return;
    setState(() => _saving = true);
    final String merchant = _merchant.text.trim();
    await widget.state.store.updateTransaction(
      id,
      category: _category,
      merchant: merchant.isEmpty ? null : merchant,
      kind: _kind,
    );
    if (_learn && merchant.isNotEmpty) {
      await widget.state.store.learnMerchantCategory(merchant, _category);
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    await widget.onChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          _learn && merchant.isNotEmpty
              ? 'Saved · future $merchant transactions will use $_category'
              : 'Saved',
        ),
      ),
    );
  }

  Future<void> _toggleExcluded(bool excluded) async {
    final int? id = (widget.row['id'] as num?)?.toInt();
    if (id == null) return;
    await widget.state.store.setTransactionExcluded(id, excluded);
    if (!mounted) return;
    Navigator.of(context).pop();
    await widget.onChanged();
    if (!mounted) return;
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          excluded
              ? 'Removed from totals and lists'
              : 'Restored to totals and lists',
        ),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            await widget.state.store.setTransactionExcluded(id, !excluded);
            await widget.onChanged();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final bool excluded = ((widget.row['excluded'] as num?)?.toInt() ?? 0) == 1;
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text('Edit transaction', style: Typo.title(skin.text, size: 18)),
          const SizedBox(height: 4),
          Text(
            'The original SMS is never changed — only how SMSGrid reads it.',
            style: Typo.body(skin.textFaint, size: 11.5),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _merchant,
            style: Typo.body(skin.text, size: 14),
            decoration: const InputDecoration(
              labelText: 'Merchant',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _category,
            decoration: const InputDecoration(
              labelText: 'Category',
              border: OutlineInputBorder(),
            ),
            items: <DropdownMenuItem<String>>[
              for (final String c in kSpendCategories)
                DropdownMenuItem<String>(
                  value: c,
                  child: Text(c[0].toUpperCase() + c.substring(1)),
                ),
            ],
            onChanged: (String? v) {
              if (v != null) setState(() => _category = v);
            },
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            initialValue: _kind,
            decoration: const InputDecoration(
              labelText: 'Kind',
              border: OutlineInputBorder(),
            ),
            items: <DropdownMenuItem<String>>[
              for (final TxKind t in TxKind.values)
                DropdownMenuItem<String>(
                  value: t.wire,
                  child: Text(txKindLabel(t.wire)),
                ),
            ],
            onChanged: (String? v) {
              if (v != null) setState(() => _kind = v);
            },
          ),
          const SizedBox(height: 6),
          CheckboxListTile(
            value: _learn,
            onChanged: (bool? v) => setState(() => _learn = v ?? false),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
            title: Text(
              'Use this category for future transactions from this merchant',
              style: Typo.body(skin.textDim, size: 12),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: _saving ? null : () => _toggleExcluded(!excluded),
                icon: Icon(
                  excluded ? Icons.restore_rounded : Icons.visibility_off_rounded,
                  size: 16,
                ),
                label: Text(excluded ? 'Restore to totals' : 'Remove from totals'),
              ),
              const Spacer(),
              FilledButton(
                onPressed: _saving ? null : _save,
                child: const Text('Save'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
