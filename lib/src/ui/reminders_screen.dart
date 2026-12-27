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
import '../core/snooze.dart';
import '../core/sort.dart' show kOverdueGraceMs;
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart' show MessageDetailScreen;
import 'shell.dart';

/// Whether a reminder row points at a message at all.
///
/// `reminders.message_id` is `NOT NULL` and a reminder the owner typed by hand
/// is stored with `message_id = 0` — it has no message, and there is no row with
/// id 0. Treating "no source" as `null` therefore read a hand-added reminder as
/// one whose message had been deleted, and the owner got "that message was
/// hidden" for a bill they had just typed in. Zero and negative both mean no
/// message.
bool reminderHasSource(int? messageId) => messageId != null && messageId > 0;

final RegExp _pnrInText = RegExp(
  // The separator varies: "PNR 4512879032", "PNR-7006199038", "PNR: ABC1234567".
  // A bare `\s*` missed the hyphenated form, so a real PNR in the message body
  // produced no reference on the row at all.
  r'\b(?:pnr|pnp)[\s\-:#.]*(?:no\.?|number)?[\s\-:]*([0-9]{8,12}|[A-Z]{2,3}[0-9]{6,8})\b',
  caseSensitive: false,
);
final RegExp _flightInText = RegExp(r'\b(\d[A-Z]\s?-?\s?\d{3,4})\b');

/// The reference a ticket carries, from the fields that are actually stored.
///
/// The body's PNR was kept in the reminder's `notes` at parse time and also
/// lands in the title ("Train · PNR 4512879032"); a flight has no PNR, so its
/// number is the reference. Nothing is re-parsed from the message here: a row
/// must be readable without loading its message, because the message may since
/// have been hidden. Returns null when there is no reference to show — an
/// appointment has none, and inventing one would be a lie on the row.
///
/// A reference the title already shows is not repeated: "Indigo · 6E-5122" with
/// "6E-5122" printed underneath is the same fact twice, and on a 390px row it
/// costs a line that could carry the date.
String? reminderReference(Map<String, Object?> row) {
  if ((row['kind'] as String?) != 'travel') return null;
  final String title = '${row['title'] ?? ''}';
  final String notes = '${row['notes'] ?? ''}';
  final String stored = '${row['ref_no'] ?? ''}'.trim();
  if (stored.isNotEmpty) {
    return title.contains(stored) ? null : 'PNR $stored';
  }
  final RegExpMatch? pnr = _pnrInText.firstMatch(notes) ?? _pnrInText.firstMatch(title);
  if (pnr != null) {
    final String ref = 'PNR ${pnr.group(1)}';
    return title.contains(pnr.group(1)!) ? null : ref;
  }
  final RegExpMatch? flight = _flightInText.firstMatch(title) ?? _flightInText.firstMatch(notes);
  final String? code = flight?.group(1)?.replaceAll(' ', '');
  if (code == null) return null;
  return title.contains(code) ? null : code;
}

/// "due 14 Dec 2026" — the date as the statement prints it.
///
/// The relative label above it ("In 2 days") answers *how soon*; this answers
/// *which date*, which is the thing the owner matches against the bank's own
/// wording and the thing that tells two statements apart.
String reminderDueLine(int dueMs) => 'due ${istDateLabel(dueMs)}';

/// The small print under a reminder row, assembled from stored fields only.
///
/// Empty for kinds that have neither a date to restate nor a reference, so the
/// widget can skip the line rather than draw a blank one.
String reminderFactLine(Map<String, Object?> row, {bool includeSeat = true}) {
  final int? due = (row['due_at'] as num?)?.toInt();
  final bool pending = ((row['status'] as String?) ?? 'pending') == 'pending';
  final String? reference = reminderReference(row);
  if ((row['kind'] as String?) == 'travel') {
    final List<String> bits = <String>[
      if (due != null && pending) 'departs ${istDateTimeLabel(due)}',
      if (includeSeat && travelSeatLabel(row).isNotEmpty) travelSeatLabel(row),
      if ('${row['vehicle_no'] ?? ''}'.trim().isNotEmpty)
        'No. ${row['vehicle_no']}',
      if ('${row['travel_class'] ?? ''}'.trim().isNotEmpty)
        '${row['travel_class']}',
      if ('${row['from_code'] ?? ''}'.trim().isNotEmpty &&
          '${row['to_code'] ?? ''}'.trim().isNotEmpty)
        '${row['from_code']} → ${row['to_code']}',
      ?reference,
    ];
    return bits.join('  ·  ');
  }
  return <String>[
    if (due != null && pending) reminderDueLine(due),
    ?reference,
  ].join('  ·  ');
}

/// How long a missed due date keeps its "overdue" standing on this page.
///
/// Deliberately the rank tier's grace window ([kOverdueGraceMs] in
/// `core/sort.dart`) instead of a second number: the inbox already stops calling
/// a reminder overdue after ten days, and this page must not disagree with it
/// about what "past due" means. Ten days is also the point where a date stops
/// being news — two weeks of silence is an answer, not a backlog.
const int kDueOverdueGraceMs = kOverdueGraceMs;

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

  /// Whether the Overdue strip is the one being shown.
  ///
  /// The Due page used to draw overdue at the top of one long list, so the first
  /// thing the owner saw on opening it was what they had already missed. The
  /// front is now only what is still ahead; overdue has its own strip and its
  /// count is on the pill, so nothing is hidden.
  bool _showOverdue = false;
  /// How many rows fall in the overdue group right now, for the pill's badge.
  int get _overdueCount {
    final int now = DateTime.now().millisecondsSinceEpoch;
    return _items.where((Map<String, Object?> row) {
      return dueGroupOf(
            status: (row['status'] as String?) ?? '',
            dueAt: (row['due_at'] as num?)?.toInt(),
            nowMs: now,
          ) ==
          DueGroup.overdue;
    }).length;
  }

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
    int leadMinutes = 1440;
    bool monthly = false;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setInner) => AlertDialog(
          title: const Text('New reminder'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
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
                const SizedBox(height: 8),
                Text('Remind me', style: TextStyle(fontSize: 12, color: Colors.grey[400])),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 6,
                  children: <Widget>[
                    for (final (int m, String label) in <(int, String)>[
                      (60, '1 hour before'),
                      (180, '3 hours before'),
                      (1440, '1 day before'),
                      (4320, '3 days before'),
                    ])
                      ChoiceChip(
                        label: Text(label, style: const TextStyle(fontSize: 11)),
                        selected: leadMinutes == m,
                        onSelected: (_) => setInner(() => leadMinutes = m),
                      ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: const Text('Repeat monthly',
                      style: TextStyle(fontSize: 13)),
                  value: monthly,
                  onChanged: (bool v) => setInner(() => monthly = v),
                ),
              ],
            ),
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
        leadMinutes: leadMinutes,
        recurrence: monthly ? 'monthly' : null,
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
                ? 'Bills, tickets and appointments'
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
          if (_tab == 0 && !_loading)
            _DueOverviewCard(
              rows: _items,
              skin: skin,
              hidden: widget.state.numbersHidden,
              onShowOverdue: () => setState(() => _showOverdue = true),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(
              children: <Widget>[
                // The type pills scroll if they must; the Current/Overdue
                // switch is pinned, because the overdue count is the whole point
                // of the front tab staying honest. Four pills in one row measured
                // 409px at 390 wide, so the Overdue badge — the one thing that
                // says "you have 2 late bills" — was the part cut off the edge.
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: <Widget>[
                        FilterPill(
                          label: 'Bills & tickets',
                          selected: _tab == 0,
                          onTap: () => setState(() {
                            _tab = 0;
                            // Parcels has no overdue strip, so coming back to
                            // bills must not land on a strip that is not drawn.
                            _showOverdue = false;
                          }),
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
                ),
                // Overdue is a strip of the bills list, reached from here so the
                // front of the page is only what is still ahead of you. The
                // count stays visible, so nothing is hidden — one tap away, not
                // gone. An ignored reminder still demotes to `older` after the
                // grace window, so this badge empties itself.
                if (_tab == 0) ...<Widget>[
                  const SizedBox(width: 10),
                  _DueSwitch(
                    skin: skin,
                    overdue: _showOverdue,
                    count: _overdueCount,
                    onSelect: (bool overdue) => setState(() => _showOverdue = overdue),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _tab == 0
                    ? _ReminderList(
                        items: _items,
                        showSettled: _showDone,
                        onlyOverdue: _showOverdue,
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

/// The Current / Overdue switch, as one control rather than two pills.
///
/// Drawn as a single segmented control because the two halves are one question —
/// "which half of the list am I looking at" — and because two separate pills
/// plus Bills/Parcels measured 409px on a 390px phone, which clipped the overdue
/// count off the screen edge. The badge is why this control is pinned rather
/// than scrolled: the count has to be visible from the front tab, or hiding
/// overdue behind a tab would be hiding it altogether.
class _DueSwitch extends StatelessWidget {
  const _DueSwitch({
    required this.skin,
    required this.overdue,
    required this.count,
    required this.onSelect,
  });

  final Skin skin;
  final bool overdue;
  final int count;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    Widget half({
      required String label,
      required bool selected,
      required Color tint,
      required int? badge,
      required VoidCallback onTap,
    }) {
      return Semantics(
        button: true,
        selected: selected,
        label: badge == null ? label : '$label, $badge',
        excludeSemantics: true,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(999),
              color: selected ? tint.withValues(alpha: skin.dark ? 0.22 : 0.14) : Colors.transparent,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  label,
                  style: Typo.body(
                    selected ? tint : skin.textDim,
                    size: 12,
                    weight: FontWeight.w600,
                    height: 1.1,
                  ),
                ),
                if (badge != null && badge > 0) ...<Widget>[
                  const SizedBox(width: 5),
                  Text(
                    '$badge',
                    style: Typo.num(selected ? tint : skin.textFaint,
                        size: 11, weight: FontWeight.w600),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        color: skin.surface.withValues(alpha: 0.55),
        border: Border.all(color: skin.line),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          half(
            label: 'Current',
            selected: !overdue,
            tint: skin.accent,
            badge: null,
            onTap: () => onSelect(false),
          ),
          half(
            label: 'Overdue',
            selected: overdue,
            tint: skin.danger,
            badge: count,
            onTap: () => onSelect(true),
          ),
        ],
      ),
    );
  }
}

class _ReminderList extends StatelessWidget {
  const _ReminderList({
    required this.items,
    required this.showSettled,
    required this.onlyOverdue,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final List<Map<String, Object?>> items;

  /// Whether the header's history toggle is on. It governs [DueGroup.older] as
  /// well as [DueGroup.settled]: a reminder ignored for a fortnight is history
  /// too, and showing it by default is how the page stopped being about now.
  final bool showSettled;

  /// When true, draw only the overdue group — the Overdue strip. When false,
  /// draw everything except overdue, so the front is what is still ahead. A row
  /// belongs to exactly one strip, so nothing can appear twice or vanish.
  final bool onlyOverdue;

  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final Map<DueGroup, List<Map<String, Object?>>> byGroup =
        <DueGroup, List<Map<String, Object?>>>{
      for (final DueGroup group in DueGroup.values) group: <Map<String, Object?>>[],
    };
    for (final Map<String, Object?> row in items) {
      final DueGroup group = dueGroupOf(
        status: (row['status'] as String?) ?? '',
        dueAt: (row['due_at'] as num?)?.toInt(),
        nowMs: now,
      );
      byGroup[group]!.add(row);
    }
    // Declaration order is draw order, so overdue is already at the top.
    // The two strips are exclusive: Current draws everything except overdue,
    // Overdue draws only it.
    final List<DueGroup> groups = <DueGroup>[
      for (final DueGroup group in DueGroup.values)
        if (byGroup[group]!.isNotEmpty &&
            stripDraws(
              group: group,
              onlyOverdue: onlyOverdue,
              showSettled: showSettled,
            ))
          group,
    ];
    if (groups.isEmpty) {
      return onlyOverdue
          ? const EmptyState(
              icon: Icons.check_circle_outline_rounded,
              title: 'Nothing overdue',
              message: 'Every bill and ticket on this page is still ahead of its date.',
            )
          : const EmptyState(
              icon: Icons.event_available_rounded,
              title: 'Nothing due',
              message:
                  'Bills, tickets and appointments found in your messages land here with their due date. Add your own with the + button.',
            );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      itemCount: groups.length,
      itemBuilder: (BuildContext context, int index) {
        final DueGroup group = groups[index];
        final List<Map<String, Object?>> rows = byGroup[group]!;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: EdgeInsets.fromLTRB(4, index == 0 ? 0 : 14, 4, 8),
              child: Row(
                children: <Widget>[
                  Text(group.label.toUpperCase(),
                      style: Typo.label(group.color(skin), size: 10.5)),
                  const SizedBox(width: 8),
                  Text('${rows.length}', style: Typo.num(skin.textFaint, size: 10.5)),
                ],
              ),
            ),
            for (final Map<String, Object?> row in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _ReminderCard(
                  row: row,
                  group: group,
                  skin: skin,
                  state: state,
                  onChanged: onChanged,
                ),
              ),
          ],
        );
      },
    );
  }
}

/// A section of the Due tab, declared in drawing order.
///
/// Which strip a group is drawn on.
///
/// One predicate, used by the list and by its tests, because the failure mode
/// here is two places disagreeing: a row drawn on both strips (the owner sees
/// the same bill twice) or on neither (a bill disappears). Passing
/// [onlyOverdue] true means the Overdue strip is showing.
bool stripDraws({
  required DueGroup group,
  required bool onlyOverdue,
  bool showSettled = true,
}) {
  if (!showSettled && group.isHistory) return false;
  return (group == DueGroup.overdue) == onlyOverdue;
}

/// What is late comes first because it is the only thing on the page that has
/// already cost the owner something. [older] exists so that silence stays
/// reachable without competing for attention: it is history, not work.
enum DueGroup {
  /// Pending and past due by no more than [kDueOverdueGraceMs].
  overdue('Overdue'),

  /// Pending and due within the next 24 hours.
  today('Today'),

  /// Pending and due within the next week.
  week('This week'),

  /// Pending with a date further out, or with no date at all.
  later('Later'),

  /// Pending and ignored past [kDueOverdueGraceMs]. Demoted, never scolded.
  older('Older'),

  /// No longer pending: paid, done or otherwise closed.
  settled('Settled'),

  /// A status this build cannot classify, so it is not drawn at all.
  none('');

  const DueGroup(this.label);

  /// Section heading. Empty for [none], which has no heading because it is
  /// never drawn.
  final String label;

  Color color(Skin skin) {
    switch (this) {
      case DueGroup.overdue:
        return skin.danger;
      case DueGroup.today:
        return skin.warning;
      case DueGroup.settled:
        return skin.textFaint;
      case DueGroup.older:
        return skin.textDim;
      default:
        return skin.accent;
    }
  }

  /// Whether the section is history: only shown while the toggle is on, so the
  /// default view is what is actually current.
  bool get isHistory => this == DueGroup.older || this == DueGroup.settled;
}

/// Which section of the Due tab a reminder belongs in.
///
/// Pure and top-level on purpose: the sections, the header caption and the tests
/// have to agree on what "overdue" means, and they only keep agreeing if one
/// function decides it from an explicit clock.
///
/// A pending reminder past its date is [DueGroup.overdue] until
/// [kDueOverdueGraceMs] has passed and [DueGroup.older] afterwards. A reminder
/// that is no longer pending is [DueGroup.settled] — it needs no decision, so it
/// cannot be late.
DueGroup dueGroupOf({
  required String status,
  int? dueAt,
  required int nowMs,
}) {
  if (status.isEmpty) return DueGroup.none;
  if (status != 'pending') return DueGroup.settled;
  if (dueAt == null) return DueGroup.later;
  final int delta = dueAt - nowMs;
  if (delta < 0) {
    return -delta > kDueOverdueGraceMs ? DueGroup.older : DueGroup.overdue;
  }
  if (delta < 86400000) return DueGroup.today;
  if (delta < 7 * 86400000) return DueGroup.week;
  return DueGroup.later;
}

/// The Due tab's one-line summary: what is current, and how much of it is late.
///
/// Counts exactly what the default view draws, so the caption cannot promise a
/// section that is not there. Reminders past the grace window are neither
/// active nor overdue — demoting them is the point. The overdue tail is omitted
/// at zero to keep the caption to one short phrase at phone width.
String dueCaption(List<Map<String, Object?>> rows, {required int nowMs}) {
  int active = 0;
  int overdue = 0;
  for (final Map<String, Object?> row in rows) {
    final DueGroup group = dueGroupOf(
      status: (row['status'] as String?) ?? '',
      dueAt: (row['due_at'] as num?)?.toInt(),
      nowMs: nowMs,
    );
    if (group.isHistory || group == DueGroup.none) continue;
    active++;
    if (group == DueGroup.overdue) overdue++;
  }
  return overdue == 0 ? '$active active' : '$active active · $overdue overdue';
}

/// The numbers a person needs before reading the list: how much is still to
/// pay, how many items are active, and how much of it is already late.
class DueOverview {
  const DueOverview({
    required this.activeCount,
    required this.overdueCount,
    required this.totalAmount,
    required this.overdueAmount,
    required this.ticketCount,
  });

  final int activeCount;
  final int overdueCount;
  final double totalAmount;
  final double overdueAmount;
  final int ticketCount;

  bool get isEmpty => activeCount == 0;
}

DueOverview dueOverviewOf(List<Map<String, Object?>> rows, {required int nowMs}) {
  int active = 0;
  int overdue = 0;
  int tickets = 0;
  double total = 0;
  double overdueAmt = 0;
  for (final Map<String, Object?> row in rows) {
    final DueGroup group = dueGroupOf(
      status: (row['status'] as String?) ?? '',
      dueAt: (row['due_at'] as num?)?.toInt(),
      nowMs: nowMs,
    );
    if (group.isHistory || group == DueGroup.none) continue;
    active++;
    final double? amount = (row['amount'] as num?)?.toDouble();
    if (amount != null && amount > 0) {
      total += amount;
      if (group == DueGroup.overdue) overdueAmt += amount;
    } else {
      tickets++;
    }
    if (group == DueGroup.overdue) overdue++;
  }
  return DueOverview(
    activeCount: active,
    overdueCount: overdue,
    totalAmount: total,
    overdueAmount: overdueAmt,
    ticketCount: tickets,
  );
}

/// Compact overview card at the top of Due: money first, counts second.
class _DueOverviewCard extends StatelessWidget {
  const _DueOverviewCard({
    required this.rows,
    required this.skin,
    required this.hidden,
    required this.onShowOverdue,
  });

  final List<Map<String, Object?>> rows;
  final Skin skin;
  final bool hidden;
  final VoidCallback onShowOverdue;

  @override
  Widget build(BuildContext context) {
    final DueOverview o =
        dueOverviewOf(rows, nowMs: DateTime.now().millisecondsSinceEpoch);
    if (o.isEmpty) return const SizedBox.shrink();
    final String amount = hidden ? kHiddenMoney : money(o.totalAmount);
    final String activeText = o.totalAmount > 0
        ? '${o.activeCount} ${o.activeCount == 1 ? 'item' : 'items'} · ${_rangeText(o)}'
        : '${o.activeCount} ${o.activeCount == 1 ? 'item' : 'items'} to do';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Glass(
        padding: const EdgeInsets.fromLTRB(16, 13, 14, 13),
        glow: o.overdueCount > 0 ? skin.warning : skin.accent,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    o.totalAmount > 0 ? 'STILL TO PAY' : 'STILL TO DO',
                    style: Typo.label(skin.textFaint),
                  ),
                  const SizedBox(height: 3),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      o.totalAmount > 0 ? amount : '${o.activeCount}',
                      maxLines: 1,
                      style: Typo.hero(skin.text, size: 30),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(activeText,
                      style: Typo.body(skin.textFaint, size: 11, height: 1.35)),
                ],
              ),
            ),
            const SizedBox(width: 10),
            if (o.overdueCount > 0)
              InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: onShowOverdue,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: skin.danger.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: skin.danger.withValues(alpha: 0.32)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Icon(Icons.error_outline_rounded, size: 16, color: skin.danger),
                      const SizedBox(height: 3),
                      Text(
                        '${o.overdueCount} overdue',
                        style: Typo.body(skin.danger, size: 11.5,
                            weight: FontWeight.w600),
                      ),
                      if (o.overdueAmount > 0)
                        Text(
                          hidden ? kHiddenMoney : money(o.overdueAmount),
                          style: Typo.num(skin.danger, size: 11,
                              weight: FontWeight.w600),
                        ),
                    ],
                  ),
                ),
              )
            else
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: skin.positive.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: skin.positive.withValues(alpha: 0.28)),
                ),
                child: Column(
                  children: <Widget>[
                    Icon(Icons.check_circle_outline_rounded,
                        size: 16, color: skin.positive),
                    const SizedBox(height: 3),
                    Text('On track',
                        style: Typo.body(skin.positive, size: 11.5,
                            weight: FontWeight.w600)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String _rangeText(DueOverview o) {
    final int bills = o.activeCount - o.ticketCount;
    final String b = bills == 0
        ? ''
        : '$bills ${bills == 1 ? 'bill' : 'bills'}';
    final String t = o.ticketCount == 0
        ? ''
        : '${o.ticketCount} ${o.ticketCount == 1 ? 'ticket' : 'tickets'}';
    final String joined = <String>[if (b.isNotEmpty) b, if (t.isNotEmpty) t].join(' + ');
    return joined.isEmpty ? '${o.activeCount} active' : joined;
  }
}

class _ReminderCard extends StatelessWidget {
  const _ReminderCard({
    required this.row,
    required this.group,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final Map<String, Object?> row;

  /// The section this card was drawn under, which is the single source of its
  /// colour: a card must look like the heading it sits beneath.
  final DueGroup group;

  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  /// The date line under the title.
  ///
  /// Past the grace window the plain date replaces "12 days overdue": the count
  /// is the scolding this page exists to stop, and the date is all the owner
  /// still needs to decide whether the thing was actually dealt with.
  String _whenText(int due) {
    if (((row['status'] as String?) ?? '') == 'paid') return 'Paid';
    if (group.isHistory) return absoluteTime(due);
    return dueLabel(due);
  }

  /// Whether the title already ends in the money figure.
  ///
  /// Bills are titled "SBI payment — ₹12,480", so drawing the amount again
  /// underneath is noise. The previous line skipped the amount whenever the
  /// title contained a rupee sign *anywhere*, which hid the figure on any title
  /// with a refund or a limit in it; checking the tail is what the title
  /// actually promises.
  bool get _titleCarriesAmount {
    final String title = '${row['title'] ?? ''}'.trim();
    return RegExp(r'₹\s*[\d,]+(\.\d+)?$').hasMatch(title);
  }

  /// The title without the trailing amount when the amount is shown at the
  /// right edge: "ICICI Bank payment — ₹4,044" becomes "ICICI Bank payment".
  String get _displayTitle {
    final String raw = '${row['title'] ?? 'Reminder'}'.trim();
    if (!_titleCarriesAmount || row['amount'] == null) return raw;
    final String stripped = raw
        .replaceFirst(RegExp(r'\s*[—\-–]\s*₹\s*[\d,]+(?:\.\d+)?\s*$'), '')
        .trim();
    return stripped.isEmpty ? raw : stripped;
  }

  Future<void> _openSource(BuildContext context) async {
    final int? messageId = (row['message_id'] as num?)?.toInt();
    // A hand-added reminder is stored with `message_id = 0`, not null (the
    // column is NOT NULL). Reading only null as "no source" sent the owner to
    // "that message was hidden" for a bill they had just typed in.
    if (!reminderHasSource(messageId)) {
      await _showHandmadeDetail(context);
      return;
    }
    final Map<String, Object?>? message = await state.store.liveMessage(messageId!);
    if (!context.mounted) return;
    if (message == null) {
      // Hidden, or from a blocked sender. One line, not a blank page.
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('That message was hidden or blocked, so it no longer opens.'),
        ),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MessageDetailScreen(
          state: state,
          message: message,
        ),
      ),
    );
  }

  Future<void> _showHandmadeDetail(BuildContext context) async {
    final int? due = (row['due_at'] as num?)?.toInt();
    final double? amount = (row['amount'] as num?)?.toDouble();
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text('${row['title'] ?? 'Reminder'}',
                style: Typo.body(skin.text, size: 16)),
            const SizedBox(height: 10),
            if (amount != null)
              Text('Amount  ${money(amount)}',
                  style: Typo.body(skin.textDim, size: 13)),
            if (due != null)
              Text('Due  ${absoluteTime(due)}',
                  style: Typo.body(skin.textDim, size: 13)),
            const SizedBox(height: 10),
            Text(
              'Added by hand, so there is no message to open.',
              style: Typo.body(skin.textFaint, size: 12),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String kind = (row['kind'] as String?) ?? 'custom';
    final String status = (row['status'] as String?) ?? 'pending';
    final int? due = (row['due_at'] as num?)?.toInt();
    final double? amount = (row['amount'] as num?)?.toDouble();
    final int id = (row['id']! as num).toInt();
    final bool pending = status == 'pending';
    final bool overdue = group == DueGroup.overdue;
    final Color tint = overdue ? skin.danger : (group.isHistory ? skin.textDim : skin.accent);

    return Glass(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 8),
      borderColor: overdue ? skin.danger.withValues(alpha: 0.35) : null,
      // The whole card opens the message it was parsed from.
      onTap: () => _openSource(context),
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
                  color: tint.withValues(alpha: 0.10),
                ),
                child: Icon(_iconFor(kind), size: 15, color: tint),
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      _displayTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(
                        pending ? skin.text : skin.textDim,
                        size: 14,
                        weight: FontWeight.w600,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 3),
                    // Two lines of fact, not one run-on: bills lead with the
                    // money owed and when, tickets with the reference and the
                    // date. Before this a bill row showed only its title and a
                    // relative date — "SBI payment — ₹12,480 · In 2 days" — so
                    // two statements from one bank were indistinguishable
                    // without opening each one.
                    Row(
                      children: <Widget>[
                        if (due != null)
                          Text(
                            _whenText(due),
                            style: Typo.body(overdue ? skin.danger : skin.textFaint, size: 11),
                          ),
                        if (amount != null && !_titleCarriesAmount) ...<Widget>[
                          Text('  ·  ', style: Typo.body(skin.textFaint, size: 11)),
                          Text(money(amount), style: Typo.num(skin.textDim, size: 11)),
                        ],
                        if ((row['source'] as String?) == 'manual') ...<Widget>[
                          Text('  ·  ', style: Typo.body(skin.textFaint, size: 11)),
                          Text('yours', style: Typo.body(skin.textFaint, size: 11)),
                        ],
                        if ((row['recurrence'] as String?) == 'monthly') ...<Widget>[
                          Text('  ·  ', style: Typo.body(skin.textFaint, size: 11)),
                          Text('monthly', style: Typo.body(skin.textFaint, size: 11)),
                        ],
                      ],
                    ),
                    // The absolute date and the reference: what the row needs
                    // to be identifiable. "In 6 days" is a feeling; "18 Dec
                    // 2026" is the thing on the statement, and a PNR is the only
                    // way to tell one train from another.
                    if (reminderFactLine(row).isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        reminderFactLine(row,
                            includeSeat: !(kind == 'travel' &&
                                travelSeatLabel(row).isNotEmpty)),
                        maxLines: kind == 'travel' ? 2 : 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(
                          kind == 'travel' ? skin.textDim : skin.textFaint,
                          size: kind == 'travel' ? 11 : 10.5,
                          height: 1.35,
                          weight: kind == 'travel' ? FontWeight.w500 : FontWeight.w400,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (amount != null && amount > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 8, right: 2),
                  child: Text(
                    state.numbersHidden ? kHiddenMoney : money(amount),
                    textAlign: TextAlign.right,
                    style: Typo.num(
                      overdue ? skin.danger : (pending ? skin.text : skin.textDim),
                      size: 14.5,
                      weight: FontWeight.w700,
                    ),
                  ),
                )
              else if (kind == 'travel' && travelSeatLabel(row).isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(left: 8, right: 2),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: tint.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(9),
                    border: Border.all(color: tint.withValues(alpha: 0.28)),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        'Seat ${row['seat'] ?? ''}',
                        style: Typo.num(tint, size: 11.5, weight: FontWeight.w700),
                      ),
                      if ('${row['coach'] ?? ''}'.trim().isNotEmpty)
                        Text(
                          '${row['coach']}',
                          style: Typo.body(tint, size: 10, weight: FontWeight.w600),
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
                      case 'schedule':
                        final int currentLead =
                            ((row['lead_minutes'] as num?)?.toInt() ?? 1440);
                        bool monthly =
                            (row['recurrence'] as String?) == 'monthly';
                        int lead = currentLead;
                        final bool? saved = await showDialog<bool>(
                          context: context,
                          builder: (BuildContext ctx) => StatefulBuilder(
                            builder: (BuildContext ctx, StateSetter setInner) =>
                                AlertDialog(
                              title: const Text('Reminder timing'),
                              content: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  const Text('When should it notify?',
                                      style: TextStyle(fontSize: 12)),
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 6,
                                    children: <Widget>[
                                      for (final (int m, String label)
                                          in <(int, String)>[
                                        (60, '1 hour'),
                                        (180, '3 hours'),
                                        (1440, '1 day'),
                                        (4320, '3 days'),
                                      ])
                                        ChoiceChip(
                                          label: Text(label,
                                              style:
                                                  const TextStyle(fontSize: 11)),
                                          selected: lead == m,
                                          onSelected: (_) =>
                                              setInner(() => lead = m),
                                        ),
                                    ],
                                  ),
                                  SwitchListTile(
                                    contentPadding: EdgeInsets.zero,
                                    dense: true,
                                    title: const Text('Repeat monthly',
                                        style: TextStyle(fontSize: 13)),
                                    value: monthly,
                                    onChanged: (bool v) =>
                                        setInner(() => monthly = v),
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
                          ),
                        );
                        if (saved == true) {
                          await state.store.updateReminder(
                            id,
                            leadMinutes: lead,
                            recurrence: monthly ? 'monthly' : null,
                            clearRecurrence: !monthly,
                          );
                          await onChanged();
                        }
                      case 'delete':
                        await state.store.deleteReminder(id);
                        await onChanged();
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    const PopupMenuItem<String>(value: 'rename', child: Text('Rename')),
                    const PopupMenuItem<String>(value: 'schedule', child: Text('Timing & repeat')),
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
                    child: Text('Done', style: Typo.body(skin.accent, size: 12, weight: FontWeight.w600)),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 30),
                    ),
                    // Three choices, not one "+1 day": a reminder is snoozed for a
                    // reason, and "this evening" is what somebody tapping at lunch
                    // actually means. The sheet names the time it will ring again
                    // rather than making the owner work it out.
                    onPressed: () => showSnoozeSheet(
                      context,
                      skin: skin,
                      title: '${row['title'] ?? 'Reminder'}',
                      nowMs: DateTime.now().millisecondsSinceEpoch,
                      onPick: (SnoozeChoice c) async {
                        final int until = snoozeUntil(
                            c, DateTime.now().millisecondsSinceEpoch);
                        await state.store.snoozeReminder(id, until);
                        await onChanged();
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(snoozedMessage(
                                '${row['title'] ?? 'This reminder'}', until)),
                          ),
                        );
                      },
                    ),
                    child: Text('Snooze', style: Typo.body(skin.textDim, size: 12)),
                  ),
                  const Spacer(),
                  if (overdue)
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

/// The snooze sheet: three choices, each naming the time it will ring.
///
/// The times are computed once, when the sheet opens, and shown on the buttons. A
/// choice called "This evening" that quietly means 20:00 because it is already
/// 19:00 is a small lie, and the snoozeUntil rules have that fallback — so the
/// button says the actual time rather than the option's name alone.
Future<void> showSnoozeSheet(
  BuildContext context, {
  required Skin skin,
  required String title,
  required int nowMs,
  required Future<void> Function(SnoozeChoice choice) onPick,
}) async {
  final SnoozeChoice? choice = await showModalBottomSheet<SnoozeChoice>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (BuildContext ctx) {
      final Skin s = SkinScope.of(ctx);
      return Glass(
        radius: 22,
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Typo.title(s.text, size: 15)),
            const SizedBox(height: 4),
            Text('When should this remind you again?',
                style: Typo.body(s.textFaint, size: 11.5)),
            const SizedBox(height: 12),
            for (final SnoozeChoice c in SnoozeChoice.values)
              _SnoozeRow(
                label: snoozeLabel(c),
                when: _clockFor(snoozeUntil(c, nowMs)),
                skin: s,
                onTap: () => Navigator.of(ctx).pop(c),
              ),
            const SizedBox(height: 6),
            Text(
              'The bill is still due when it is due. Snoozing only moves the '
              'reminder.',
              style: Typo.body(s.textFaint, size: 10.5, height: 1.4),
            ),
          ],
        ),
      );
    },
  );
  if (choice != null) await onPick(choice);
}

/// "18:00" in the phone's own clock, which is the only clock the owner reads.
String _clockFor(int ms) {
  final DateTime t = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}

class _SnoozeRow extends StatelessWidget {
  const _SnoozeRow({
    required this.label,
    required this.when,
    required this.skin,
    required this.onTap,
  });

  final String label;
  final String when;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: '$label, $when',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
          child: Row(
            children: <Widget>[
              Icon(Icons.snooze_rounded, size: 18, color: skin.accent),
              const SizedBox(width: 12),
              Expanded(
                child: Text(label,
                    style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
              ),
              Text(when, style: Typo.num(skin.textDim, size: 13)),
            ],
          ),
        ),
      ),
    );
  }
}
