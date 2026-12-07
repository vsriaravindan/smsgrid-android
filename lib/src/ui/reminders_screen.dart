/// Reminders and parcels.
///
/// Two tabs, because they are the same question — "what is coming and when" —
/// and a parcel is a reminder with a stepper. The previous build had a
/// Reminders screen that listed every bill it had ever parsed, overdue by
/// default, with no way to add one, edit one or delete one. This one groups by
/// urgency, supports the full lifecycle, and shows what the app did on its own.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'shell.dart';

class RemindersScreen extends StatefulWidget {
  const RemindersScreen({super.key, required this.state});

  final AppState state;

  @override
  State<RemindersScreen> createState() => _RemindersScreenState();
}

class _RemindersScreenState extends State<RemindersScreen> {
  List<Map<String, Object?>> _items = <Map<String, Object?>>[];
  List<Map<String, Object?>> _parcels = <Map<String, Object?>>[];
  bool _loading = true;
  bool _showDone = false;
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      await _loadUnsafe();
    } catch (error) {
      if (!mounted) return;
      setState(() => _loading = false);
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Could not read the local database: $error')),
      );
    }
  }

  Future<void> _loadUnsafe() async {
    final List<Map<String, Object?>> rows =
        await widget.state.store.reminders(pendingOnly: !_showDone);
    final List<Map<String, Object?>> parcels = await widget.state.store.deliveries();
    if (!mounted) return;
    setState(() {
      _items = rows;
      _parcels = parcels;
      _loading = false;
    });
  }

  Future<void> _afterChange() async {
    await widget.state.scheduleReminders();
    await widget.state.refreshCounts();
    await _load();
  }

  Future<void> _addReminder() async {
    final TextEditingController title = TextEditingController();
    DateTime when = DateTime.now().add(const Duration(days: 1));
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setInner) => AlertDialog(
          title: const Text('New reminder'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: title,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'What is it for?'),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Text(absoluteTime(when.millisecondsSinceEpoch)),
                  const Spacer(),
                  TextButton(
                    onPressed: () async {
                      final DateTime? picked = await showDatePicker(
                        context: ctx,
                        initialDate: when,
                        firstDate: DateTime.now().subtract(const Duration(days: 1)),
                        lastDate: DateTime.now().add(const Duration(days: 365 * 3)),
                      );
                      if (picked != null) setInner(() => when = picked);
                    },
                    child: const Text('Change'),
                  ),
                ],
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Add')),
          ],
        ),
      ),
    );
    if (ok == true && title.text.trim().isNotEmpty) {
      final DateTime due = DateTime(when.year, when.month, when.day, 9);
      await widget.state.store.addManualReminder(
        title: title.text.trim(),
        dueAt: due.millisecondsSinceEpoch,
      );
      await _afterChange();
    }
    title.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Due',
            caption: _tab == 0
                ? '${_items.where((Map<String, Object?> r) => (r['status'] as String?) == 'pending').length} open'
                : '${_parcels.length} parcels',
            actions: <Widget>[
              RoundButton(
                icon: _showDone ? Icons.visibility_off_rounded : Icons.history_rounded,
                tooltip: _showDone ? 'Hide settled' : 'Show settled',
                color: _showDone ? skin.accent : null,
                onPressed: () {
                  setState(() => _showDone = !_showDone);
                  _load();
                },
              ),
              RoundButton(
                icon: Icons.add_rounded,
                tooltip: 'Add a reminder',
                onPressed: _addReminder,
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(
              children: <Widget>[
                FilterPill(
                  label: 'Bills & tickets',
                  selected: _tab == 0,
                  onTap: () => setState(() => _tab = 0),
                ),
                const SizedBox(width: 7),
                FilterPill(
                  label: 'Parcels',
                  selected: _tab == 1,
                  color: skin.accent2,
                  count: _parcels.where((Map<String, Object?> p) {
                    return (p['status'] as String?) != 'delivered';
                  }).length,
                  onTap: () => setState(() => _tab = 1),
                ),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _tab == 0
                    ? _ReminderList(
                        items: _items,
                        skin: skin,
                        state: widget.state,
                        onChanged: _afterChange,
                      )
                    : _ParcelList(
                        parcels: _parcels,
                        skin: skin,
                        state: widget.state,
                        onChanged: _afterChange,
                      ),
          ),
        ],
      ),
    );
  }
}

class _ReminderList extends StatelessWidget {
  const _ReminderList({
    required this.items,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final List<Map<String, Object?>> items;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return const EmptyState(
        icon: Icons.event_available_rounded,
        title: 'Nothing due',
        message:
            'Bills, tickets and appointments found in your messages land here with their due date. Add your own with the + button.',
      );
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<_Group> groups = <_Group>[];
    for (final _Bucket bucket in _Bucket.values) {
      final List<Map<String, Object?>> rows =
          items.where((Map<String, Object?> r) => bucket.matches(r, now)).toList();
      if (rows.isNotEmpty) groups.add(_Group(bucket, rows));
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      itemCount: groups.length,
      itemBuilder: (BuildContext context, int index) {
        final _Group group = groups[index];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: EdgeInsets.fromLTRB(4, index == 0 ? 0 : 14, 4, 8),
              child: Row(
                children: <Widget>[
                  Text(group.bucket.label.toUpperCase(),
                      style: Typo.label(group.bucket.color(skin), size: 10.5)),
                  const SizedBox(width: 8),
                  Text('${group.rows.length}', style: Typo.num(skin.textFaint, size: 10.5)),
                ],
              ),
            ),
            for (final Map<String, Object?> row in group.rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _ReminderCard(row: row, skin: skin, state: state, onChanged: onChanged),
              ),
          ],
        );
      },
    );
  }
}

enum _Bucket {
  overdue('Overdue'),
  today('Today'),
  week('This week'),
  later('Later'),
  settled('Settled');

  const _Bucket(this.label);
  final String label;

  Color color(Skin skin) {
    switch (this) {
      case _Bucket.overdue:
        return skin.danger;
      case _Bucket.today:
        return skin.warning;
      case _Bucket.settled:
        return skin.textFaint;
      default:
        return skin.accent;
    }
  }

  bool matches(Map<String, Object?> row, int now) {
    final String? status = row['status'] as String?;
    final bool pending = status == 'pending';
    if (this == _Bucket.settled) return !pending;
    if (!pending) return false;
    final int? due = (row['due_at'] as num?)?.toInt();
    if (due == null) return this == _Bucket.later;
    if (due < now) return this == _Bucket.overdue;
    final int delta = due - now;
    if (delta < 86400000) return this == _Bucket.today;
    if (delta < 7 * 86400000) return this == _Bucket.week;
    return this == _Bucket.later;
  }
}

class _Group {
  const _Group(this.bucket, this.rows);
  final _Bucket bucket;
  final List<Map<String, Object?>> rows;
}

class _ReminderCard extends StatelessWidget {
  const _ReminderCard({
    required this.row,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final String kind = (row['kind'] as String?) ?? 'custom';
    final String status = (row['status'] as String?) ?? 'pending';
    final int? due = (row['due_at'] as num?)?.toInt();
    final double? amount = (row['amount'] as num?)?.toDouble();
    final int id = (row['id']! as num).toInt();
    final bool pending = status == 'pending';
    final bool overdue = pending && due != null && due < DateTime.now().millisecondsSinceEpoch;

    return Glass(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
      borderColor: overdue ? skin.danger.withValues(alpha: 0.35) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  color: (overdue ? skin.danger : skin.accent).withValues(alpha: 0.10),
                ),
                child: Icon(
                  _iconFor(kind),
                  size: 15,
                  color: overdue ? skin.danger : skin.accent,
                ),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${row['title'] ?? 'Reminder'}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(
                        pending ? skin.text : skin.textDim,
                        size: 13.5,
                        weight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: <Widget>[
                        if (due != null)
                          Text(
                            status == 'paid'
                                ? 'Paid'
                                : (pending ? dueLabel(due) : absoluteTime(due)),
                            style: Typo.body(
                              overdue ? skin.danger : skin.textFaint,
                              size: 11,
                            ),
                          ),
                        // The title already carries the amount for bills
                        // ("SBI payment — ₹12,480"); repeating it on the next
                        // line just adds noise.
                        if (amount != null && !'${row['title']}'.contains('₹')) ...<Widget>[
                          Text('  ·  ', style: Typo.body(skin.textFaint, size: 11)),
                          Text(money(amount), style: Typo.num(skin.textDim, size: 11)),
                        ],
                        if ((row['source'] as String?) == 'manual') ...<Widget>[
                          Text('  ·  ', style: Typo.body(skin.textFaint, size: 11)),
                          Text('yours', style: Typo.body(skin.textFaint, size: 11)),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (pending)
                PopupMenuButton<String>(
                  color: skin.surface,
                  icon: Icon(Icons.more_vert_rounded, size: 18, color: skin.textFaint),
                  onSelected: (String value) async {
                    switch (value) {
                      case 'rename':
                        final TextEditingController c =
                            TextEditingController(text: (row['title'] as String?) ?? '');
                        final bool? ok = await showDialog<bool>(
                          context: context,
                          builder: (BuildContext ctx) => AlertDialog(
                            title: const Text('Rename reminder'),
                            content: TextField(controller: c, autofocus: true),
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
                        if (ok == true && c.text.trim().isNotEmpty) {
                          await state.store.updateReminder(id, title: c.text.trim());
                          await onChanged();
                        }
                        c.dispose();
                      case 'delete':
                        await state.store.deleteReminder(id);
                        await onChanged();
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    const PopupMenuItem<String>(value: 'rename', child: Text('Rename')),
                    const PopupMenuItem<String>(value: 'delete', child: Text('Delete')),
                  ],
                ),
            ],
          ),
          if (pending)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: <Widget>[
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 30),
                    ),
                    onPressed: () async {
                      await state.store.setReminderStatus(id, 'done');
                      await onChanged();
                    },
                    child: Text('Done', style: Typo.body(skin.accent, size: 12)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 30),
                    ),
                    onPressed: () async {
                      await state.store.snoozeReminder(
                        id,
                        DateTime.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
                      );
                      await onChanged();
                    },
                    child: Text('+1 day', style: Typo.body(skin.textDim, size: 12)),
                  ),
                  const Spacer(),
                  if (status == 'pending' && overdue)
                    Text('overdue', style: Typo.body(skin.danger, size: 10.5)),
                ],
              ),
            ),
        ],
      ),
    );
  }

  static IconData _iconFor(String kind) {
    switch (kind) {
      case 'bill':
        return Icons.receipt_long_rounded;
      case 'travel':
        return Icons.flight_takeoff_rounded;
      case 'delivery':
        return Icons.local_shipping_rounded;
      case 'appointment':
        return Icons.event_available_rounded;
      default:
        return Icons.notifications_rounded;
    }
  }
}

class _ParcelList extends StatelessWidget {
  const _ParcelList({
    required this.parcels,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final List<Map<String, Object?>> parcels;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  static const List<String> _steps = <String>[
    'ordered',
    'picked_up',
    'in_transit',
    'out_for_delivery',
    'delivered',
  ];

  @override
  Widget build(BuildContext context) {
    if (parcels.isEmpty) {
      return const EmptyState(
        icon: Icons.local_shipping_rounded,
        title: 'No parcels',
        message:
            'Courier messages become parcel cards here, with the newest status the courier reported.',
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      itemCount: parcels.length,
      itemBuilder: (BuildContext context, int index) {
        final Map<String, Object?> parcel = parcels[index];
        final String status = (parcel['status'] as String?) ?? 'in_transit';
        final int step = _steps.indexOf(status);
        final bool delivered = status == 'delivered';
        final int? eta = (parcel['eta'] as num?)?.toInt();
        final int? tracking = (parcel['id'] as num?)?.toInt();

        return Stagger(
          index: index,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Glass(
              radius: 18,
              padding: const EdgeInsets.all(16),
              borderColor: delivered ? skin.positive.withValues(alpha: 0.3) : null,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          (parcel['merchant'] as String?)?.trim().isNotEmpty == true
                              ? parcel['merchant'] as String
                              : ((parcel['courier'] as String?) ?? 'Parcel'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.body(skin.text, size: 14.5, weight: FontWeight.w600),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(6),
                          color: (delivered ? skin.positive : skin.accent2)
                              .withValues(alpha: 0.12),
                        ),
                        child: Text(
                          status.replaceAll('_', ' '),
                          style: Typo.body(
                            delivered ? skin.positive : skin.accent2,
                            size: 10.5,
                            weight: FontWeight.w600,
                            height: 1.15,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    <String>[
                      if ((parcel['courier'] as String?)?.isNotEmpty == true)
                        parcel['courier'] as String,
                      if ((parcel['tracking_id'] as String?)?.isNotEmpty == true)
                        '#${parcel['tracking_id']}',
                    ].join('  ·  '),
                    style: Typo.code(skin.textFaint, size: 11, weight: FontWeight.w400),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    children: <Widget>[
                      for (int i = 0; i < _steps.length; i++) ...<Widget>[
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: i <= step
                                ? (delivered ? skin.positive : skin.accent)
                                : skin.line,
                            boxShadow: i == step
                                ? <BoxShadow>[
                                    BoxShadow(
                                      color: (delivered ? skin.positive : skin.accent)
                                          .withValues(alpha: 0.5),
                                      blurRadius: 8,
                                    ),
                                  ]
                                : null,
                          ),
                        ),
                        if (i < _steps.length - 1)
                          Expanded(
                            child: Container(
                              height: 2,
                              color: i < step
                                  ? (delivered ? skin.positive : skin.accent)
                                  : skin.line,
                            ),
                          ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _steps.map((String s) => s.replaceAll('_', ' ')).join('  ›  '),
                          style: Typo.body(skin.textFaint, size: 9.5),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (eta != null && !delivered) ...<Widget>[
                        Text('ETA ${dayLabel(eta)}', style: Typo.body(skin.textDim, size: 10.5)),
                      ],
                      if (tracking != null && !delivered)
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.done_rounded, size: 16, color: skin.textFaint),
                          tooltip: 'Mark delivered',
                          onPressed: () async {
                            await state.store.setDeliveryDelivered(tracking);
                            await onChanged();
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
