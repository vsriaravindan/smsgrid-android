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
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../core/links.dart' show extractPnr, pnrEnquiryUrl;
import '../core/snooze.dart';
import '../core/sort.dart' show kOverdueGraceMs;
import '../core/tracker.dart';
import 'booking_widgets.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart' show MessageDetailScreen, travelCountdown;
import 'pnr_status.dart';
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
    final List<String> details = travelDetailBits(row);
    if (!includeSeat) {
      details.removeWhere(
        (String d) => d.startsWith('Seat ') || d.startsWith('Coach '),
      );
    }
    final List<String> bits = <String>[
      if (due != null && pending) 'departs ${istDateTimeLabel(due)}',
      ...details,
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
  List<Map<String, Object?>> _bookings = <Map<String, Object?>>[];
  List<Subscription> _subs = <Subscription>[];
  Set<String> _ignoredSubs = <String>{};
  SafeToSpend? _safe;
  bool _loading = true;
  bool _showDone = false;
  int _tab = 0; // 0 Bills · 1 Subscriptions · 2 Trips · 3 Parcels

  static const String _kIgnoredSubsKey = 'ignored_subscriptions';

  List<Map<String, Object?>> get _billItems => _items
      .where((Map<String, Object?> r) => (r['kind'] as String?) != 'travel')
      .toList();
  List<Map<String, Object?>> get _tripItems => _items
      .where((Map<String, Object?> r) => (r['kind'] as String?) == 'travel')
      .toList();

  /// Whether the Overdue strip is the one being shown.
  ///
  /// The Due page used to draw overdue at the top of one long list, so the first
  /// thing the owner saw on opening it was what they had already missed. The
  /// front is now only what is still ahead; overdue has its own strip and its
  /// count is on the pill, so nothing is hidden.
  bool _showOverdue = false;
  /// How many bill rows fall in the overdue group right now, for the badge.
  int get _overdueCount {
    final int now = DateTime.now().millisecondsSinceEpoch;
    return _billItems.where((Map<String, Object?> row) {
      return dueGroupOf(
            status: (row['status'] as String?) ?? '',
            dueAt: (row['due_at'] as num?)?.toInt(),
            nowMs: now,
          ) ==
          DueGroup.overdue;
    }).length;
  }

  /// Last dataVersion this screen loaded, for in-place refresh of a kept-alive tab.
  int _seenVersion = -1;

  static const String _cacheKey = 'tracker';

  @override
  void initState() {
    super.initState();
    _seenVersion = widget.state.dataVersion;
    widget.state.addListener(_onStateChanged);
    // Paint the last session's Tracker immediately (no spinner on a cold start),
    // then verify against the database silently.
    final bool seeded = _seedFromCache();
    _loading = !seeded;
    _load();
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

  /// Seed the pending view from the persisted snapshot. Safe to spend's clock
  /// fields are recomputed for the current time so "days till payday" and the
  /// per-day figure are never shown stale; a snapshot whose payday has already
  /// passed is ignored and the screen loads normally.
  bool _seedFromCache() {
    final Map<String, Object?>? snap = widget.state.cachedUi(_cacheKey);
    if (snap == null) return false;
    try {
      final List<Map<String, Object?>> items = _cachedRows(snap['items']);
      final List<Map<String, Object?>> parcels = _cachedRows(snap['parcels']);
      final List<Subscription> subs = <Subscription>[
        for (final Object? raw in (snap['subs'] as List<Object?>? ?? const <Object?>[]))
          if (Subscription.fromJson(raw) case final Subscription sub) sub,
      ];
      final Set<String> ignored = <String>{
        for (final Object? k in (snap['ignored'] as List<Object?>? ?? const <Object?>[])) '$k',
      };
      final Object? rawPayday = snap['payday'];
      final Object? rawBalance = snap['balance'];
      if (rawPayday is! Map || rawBalance is! num) return false;
      final int nextAt = (rawPayday['nextAt'] as num?)?.toInt() ?? 0;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nextAt <= nowMs) return false;
      final Payday payday = Payday(
        nextAt: nextAt,
        dayOfMonth: (rawPayday['dayOfMonth'] as num?)?.toInt() ?? 1,
        expectedAmount: (rawPayday['expectedAmount'] as num?)?.toDouble() ?? 0,
        detected: rawPayday['detected'] == true,
      );
      final SafeToSpend safe = safeToSpend(
        balance: rawBalance.toDouble(),
        reminders: items,
        subscriptions: subs,
        payday: payday,
        nowMs: nowMs,
      );
      _items = items;
      _parcels = parcels;
      _bookings = _cachedRows(snap['bookings']);
      _subs = subs;
      _ignoredSubs = ignored;
      _safe = safe;
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  /// Rebuild whenever app-level state changes (hide figures, fingerprint unlock,
  /// new messages), so an eye button or reveal action updates this screen even
  /// when it sits inside a shell that is not rebuilding it.
  void _onStateChanged() {
    if (!mounted) return;
    if (widget.state.dataVersion != _seenVersion) {
      _seenVersion = widget.state.dataVersion;
      // Silent: rows stay on screen while the fresh ones load; no spinner on a
      // tab the shell keeps alive.
      _load();
      return;
    }
    setState(() {});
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
    // Capture the view this load is for: toggling history mid-query must not
    // let the older answer overwrite the newer one or enter the pending cache.
    final bool showDone = _showDone;
    final int version = widget.state.dataVersion;
    final List<Map<String, Object?>> rows =
        await widget.state.store.reminders(pendingOnly: !showDone);
    final List<Map<String, Object?>> parcels = await widget.state.store.deliveries();
    final List<Map<String, Object?>> bookings =
        await widget.state.store.bookingsWithSource();
    final List<Map<String, Object?>> subRows =
        await widget.state.store.subscriptionCandidates();
    final List<Map<String, Object?>> incomeRows =
        await widget.state.store.incomeCandidates();
    final List<Map<String, Object?>> accounts =
        await widget.state.store.latestBalances();
    final String ignoredRaw =
        await widget.state.store.getSetting(_kIgnoredSubsKey) ?? '';
    final Set<String> ignored = ignoredRaw
        .split(',')
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toSet();
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final List<Subscription> subs =
        detectSubscriptions(subRows, nowMs: nowMs, ignored: ignored);
    final Payday payday = detectPayday(incomeRows, nowMs: nowMs);
    final double balance = accounts.fold<double>(
      0,
      (double sum, Map<String, Object?> r) =>
          sum + (((r['balance'] as num?) ?? 0).toDouble()),
    );
    final SafeToSpend safe = safeToSpend(
      balance: balance,
      reminders: rows,
      subscriptions: subs,
      payday: payday,
      nowMs: nowMs,
    );
    if (!mounted || showDone != _showDone || version != widget.state.dataVersion) return;
    setState(() {
      _items = rows;
      _parcels = parcels;
      _bookings = bookings;
      _subs = subs;
      _ignoredSubs = ignored;
      _safe = safe;
      _loading = false;
    });
    // Only the default pending view is cached: the history view shares the
    // screen but not the snapshot, and Safe to Spend only speaks for pending.
    if (!showDone) {
      widget.state.putUiCache(_cacheKey, <String, Object?>{
        'items': rows,
        'parcels': parcels,
        'bookings': bookings,
        'subs': <Map<String, Object?>>[for (final Subscription sub in subs) sub.toJson()],
        'ignored': ignored.toList(),
        'balance': balance,
        'payday': <String, Object?>{
          'nextAt': payday.nextAt,
          'dayOfMonth': payday.dayOfMonth,
          'expectedAmount': payday.expectedAmount,
          'detected': payday.detected,
        },
      });
    } else {
      // History is not what the cached pending view describes, and changes made
      // while it is open (e.g. restoring a settled bill) must not leave the
      // pending snapshot pretending nothing happened.
      widget.state.dropUiCache(_cacheKey);
    }
  }

  Future<void> _afterChange() async {
    await widget.state.scheduleReminders();
    await widget.state.refreshCounts();
    await _load();
  }

  Future<void> _ignoreSubscription(Subscription sub) async {
    final Set<String> next = <String>{..._ignoredSubs, sub.key};
    await widget.state.store.setSetting(_kIgnoredSubsKey, next.join(','));
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('${sub.merchant} hidden from subscriptions'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            final Set<String> restored = <String>{...next}..remove(sub.key);
            await widget.state.store
                .setSetting(_kIgnoredSubsKey, restored.join(','));
            await _load();
          },
        ),
      ),
    );
  }

  Future<void> _addReminder() async {
    final TextEditingController title = TextEditingController();
    final TextEditingController notes = TextEditingController();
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
                const SizedBox(height: 8),
                TextField(
                  controller: notes,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: 'Notes (optional)',
                    hintText: 'Account number, amount, phone number…',
                  ),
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
        notes: notes.text.trim().isEmpty ? null : notes.text.trim(),
        leadMinutes: leadMinutes,
        recurrence: monthly ? 'monthly' : null,
      );
      await _afterChange();
    }
    title.dispose();
    notes.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final List<Map<String, Object?>> bills = _billItems;
    final List<Map<String, Object?>> trips = _tripItems;
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    // History is not work: a journey whose time has passed, or a delivery with
    // no courier update for days, leaves the active list. The header's history
    // button brings the completed rows back, so nothing is deleted.
    final List<Map<String, Object?>> activeTrips =
        trips.where((Map<String, Object?> r) => !tripIsHistory(r, nowMs: nowMs)).toList();
    final List<Map<String, Object?>> historyTrips =
        trips.where((Map<String, Object?> r) => tripIsHistory(r, nowMs: nowMs)).toList();
    final List<Map<String, Object?>> visibleParcels = _parcels
        .where((Map<String, Object?> r) => ((r['dismissed'] as num?) ?? 0) != 1)
        .toList();
    final List<Map<String, Object?>> activeParcels =
        visibleParcels.where((Map<String, Object?> r) => !parcelIsHistory(r, nowMs: nowMs)).toList();
    final List<Map<String, Object?>> historyParcels =
        visibleParcels.where((Map<String, Object?> r) => parcelIsHistory(r, nowMs: nowMs)).toList();
    final int activeBills = bills.where((Map<String, Object?> r) {
      final DueGroup g = dueGroupOf(
        status: (r['status'] as String?) ?? '',
        dueAt: (r['due_at'] as num?)?.toInt(),
        nowMs: nowMs,
      );
      return !g.isHistory && g != DueGroup.none;
    }).length;
    final String caption = switch (_tab) {
      0 => 'Bills, subscriptions, trips — one place',
      1 => '${_subs.length} detected from your spends',
      2 => activeTrips.isEmpty && _bookings.isEmpty
          ? (historyTrips.isEmpty
              ? 'Journeys and departure alarms'
              : '${historyTrips.length} completed in History')
          : <String>[
              if (activeTrips.isNotEmpty)
                '${activeTrips.length} upcoming ${activeTrips.length == 1 ? 'journey' : 'journeys'}',
              if (_bookings.isNotEmpty)
                '${_bookings.length} ${_bookings.length == 1 ? 'booking' : 'bookings'}',
            ].join(' · '),
      _ => activeParcels.isEmpty
          ? (historyParcels.isEmpty
              ? 'Parcels on the way'
              : '${historyParcels.length} old ${historyParcels.length == 1 ? 'delivery' : 'deliveries'} in History')
          : '${activeParcels.length} ${activeParcels.length == 1 ? 'parcel' : 'parcels'} on the way',
    };
    return PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Tracker',
            caption: caption,
            actions: <Widget>[
              RoundButton(
                icon: widget.state.numbersHidden
                    ? Icons.visibility_off_rounded
                    : Icons.visibility_rounded,
                tooltip: widget.state.numbersHidden ? 'Show figures' : 'Hide figures',
                color: widget.state.numbersHidden ? skin.accent : null,
                onPressed: () async {
                  if (widget.state.numbersHidden) {
                    await widget.state.showFigures();
                  } else {
                    await widget.state.setHideNumbers(true);
                  }
                },
              ),
              RoundButton(
                icon: _showDone ? Icons.visibility_off_rounded : Icons.history_rounded,
                tooltip: _showDone ? 'Hide history' : 'Show history',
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
          if (!_loading && _safe != null)
            _SafeToSpendCard(
              safe: _safe!,
              bills: bills,
              skin: skin,
              hidden: widget.state.numbersHidden,
              balanceLocked: widget.state.biometricLock &&
                  !widget.state.balanceUnlocked,
              onReveal: () async => widget.state.unlockBalance(),
              onBills: () => setState(() {
                _tab = 0;
                _showOverdue = false;
              }),
              onSubs: () => setState(() => _tab = 1),
              onOverdue: _overdueCount > 0
                  ? () => setState(() {
                        _tab = 0;
                        _showOverdue = true;
                      })
                  : null,
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    FilterPill(
                      label: 'Bills',
                      selected: _tab == 0,
                      count: activeBills,
                      onTap: () => setState(() {
                        _tab = 0;
                        _showOverdue = false;
                      }),
                    ),
                    const SizedBox(width: 7),
                    FilterPill(
                      label: 'Subscriptions',
                      selected: _tab == 1,
                      color: skin.accent2,
                      count: _subs.length,
                      onTap: () => setState(() => _tab = 1),
                    ),
                    const SizedBox(width: 7),
                    FilterPill(
                      label: 'Trips',
                      selected: _tab == 2,
                      color: skin.warning,
                      count: activeTrips.length + _bookings.length,
                      onTap: () => setState(() => _tab = 2),
                    ),
                    const SizedBox(width: 7),
                    FilterPill(
                      label: 'Parcels',
                      selected: _tab == 3,
                      color: skin.accent3,
                      count: activeParcels.length,
                      onTap: () => setState(() => _tab = 3),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (_tab == 0 && !_loading)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      _showOverdue ? 'Only what is late' : 'Only what is ahead',
                      style: Typo.body(skin.textFaint, size: 11),
                    ),
                  ),
                  _DueSwitch(
                    skin: skin,
                    overdue: _showOverdue,
                    count: _overdueCount,
                    onSelect: (bool overdue) =>
                        setState(() => _showOverdue = overdue),
                  ),
                ],
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : switch (_tab) {
                    0 => _ReminderList(
                        items: bills,
                        showSettled: _showDone,
                        onlyOverdue: _showOverdue,
                        skin: skin,
                        state: widget.state,
                        onChanged: _afterChange,
                      ),
                    1 => _SubscriptionsTab(
                        subscriptions: _subs,
                        skin: skin,
                        state: widget.state,
                        hidden: widget.state.numbersHidden,
                        onIgnore: _ignoreSubscription,
                      ),
                    2 => _TripsTab(
                        trips: activeTrips,
                        history: historyTrips,
                        bookings: _bookings,
                        showHistory: _showDone,
                        skin: skin,
                        state: widget.state,
                        onChanged: _afterChange,
                      ),
                    _ => _ParcelList(
                        parcels: activeParcels,
                        history: historyParcels,
                        showHistory: _showDone,
                        skin: skin,
                        state: widget.state,
                        onChanged: _afterChange,
                      ),
                  },
          ),
        ],
      ),
    );
  }
}

/// Safe-to-spend at the top of Tracker: one honest per-day figure, with the
/// three numbers behind it (balance, bills, subscriptions) and an overdue chip.
class _SafeToSpendCard extends StatelessWidget {
  const _SafeToSpendCard({
    required this.safe,
    required this.bills,
    required this.skin,
    required this.hidden,
    required this.balanceLocked,
    required this.onReveal,
    required this.onBills,
    required this.onSubs,
    required this.onOverdue,
  });

  final SafeToSpend safe;
  final List<Map<String, Object?>> bills;
  final Skin skin;
  final bool hidden;
  final bool balanceLocked;
  final Future<bool> Function() onReveal;
  final VoidCallback onBills;
  final VoidCallback onSubs;
  final VoidCallback? onOverdue;

  @override
  Widget build(BuildContext context) {
    final DueOverview o =
        dueOverviewOf(bills, nowMs: DateTime.now().millisecondsSinceEpoch);
    // Balance-derived figures hide under the fingerprint lock; the rest hide
    // only when "Hide all figures" is on.
    final bool balHidden = hidden || balanceLocked;
    final String perDay = balHidden ? kHiddenMoney : money(safe.perDay.round());
    final String left = balHidden ? kHiddenMoney : money(safe.spendable);
    final String until = safe.paydayDetected
        ? 'till payday ${istDateLabel(safe.paydayAt)}'
        : 'till month end ${istDateLabel(safe.paydayAt)}';
    final String itemsText = o.ticketCount > 0
        ? '${o.activeCount} ${o.activeCount == 1 ? 'item' : 'items'} · ${_rangeText(o)}'
        : '${o.activeCount} ${o.activeCount == 1 ? 'item' : 'items'}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
      child: Glass(
        radius: 20,
        padding: const EdgeInsets.fromLTRB(16, 13, 14, 12),
        glow: safe.tight || o.overdueCount > 0 ? skin.warning : skin.accent,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text('SAFE TO SPEND', style: Typo.label(skin.textFaint)),
                      const SizedBox(height: 2),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: <Widget>[
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.centerLeft,
                              child: Text(perDay, style: Typo.hero(skin.text, size: 30)),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text('per day',
                              style: Typo.body(skin.textDim, size: 12)),
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '$left left after bills & subs · ${safe.daysLeft} ${safe.daysLeft == 1 ? 'day' : 'days'} $until',
                        style: Typo.body(skin.textFaint, size: 11, height: 1.35),
                      ),
                      if (balanceLocked) ...<Widget>[
                        const SizedBox(height: 4),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            minimumSize: const Size(0, 28),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                          onPressed: () => onReveal(),
                          icon: Icon(Icons.fingerprint_rounded,
                              size: 15, color: skin.accent),
                          label: Text('Reveal balances',
                              style: Typo.body(skin.accent, size: 11.5,
                                  weight: FontWeight.w600)),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _SafeBadge(skin: skin, safe: safe, overdue: o),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: _SafeStat(
                    label: 'Balance',
                    value: balHidden ? kHiddenMoney : money(safe.balance),
                    skin: skin,
                  ),
                ),
                Expanded(
                  child: _SafeStat(
                    label: 'Bills',
                    value: hidden ? kHiddenMoney : money(safe.billsTotal),
                    sub: itemsText,
                    skin: skin,
                    onTap: onBills,
                  ),
                ),
                Expanded(
                  child: _SafeStat(
                    label: 'Subs',
                    value: hidden ? kHiddenMoney : money(safe.subsTotal.round()),
                    sub: '${safe.subCount} before payday',
                    skin: skin,
                    onTap: onSubs,
                  ),
                ),
              ],
            ),
            if (onOverdue != null) ...<Widget>[
              const SizedBox(height: 8),
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: onOverdue,
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  decoration: BoxDecoration(
                    color: skin.danger.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: skin.danger.withValues(alpha: 0.30)),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.error_outline_rounded, size: 14, color: skin.danger),
                      const SizedBox(width: 6),
                      Text(
                        '${o.overdueCount} overdue',
                        style: Typo.body(skin.danger, size: 11.5, weight: FontWeight.w600),
                      ),
                      if (o.overdueAmount > 0) ...<Widget>[
                        const SizedBox(width: 6),
                        Text(hidden ? kHiddenMoney : money(o.overdueAmount),
                            style: Typo.num(skin.danger, size: 11, weight: FontWeight.w600)),
                      ],
                      const Spacer(),
                      Text('Review',
                          style: Typo.body(skin.danger, size: 11, weight: FontWeight.w600)),
                      Icon(Icons.chevron_right_rounded, size: 15, color: skin.danger),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  static String _rangeText(DueOverview o) {
    final int bills = o.activeCount - o.ticketCount;
    final String b = bills == 0 ? '' : '$bills ${bills == 1 ? 'bill' : 'bills'}';
    final String t = o.ticketCount == 0
        ? ''
        : '${o.ticketCount} ${o.ticketCount == 1 ? 'ticket' : 'tickets'}';
    final String joined = <String>[if (b.isNotEmpty) b, if (t.isNotEmpty) t].join(' + ');
    return joined.isEmpty ? '${o.activeCount} active' : joined;
  }
}

class _SafeBadge extends StatelessWidget {
  const _SafeBadge({required this.skin, required this.safe, required this.overdue});

  final Skin skin;
  final SafeToSpend safe;
  final DueOverview overdue;

  @override
  Widget build(BuildContext context) {
    final bool warn = safe.tight;
    final Color tint = warn ? skin.danger : skin.positive;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: tint.withValues(alpha: 0.30)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: <Widget>[
          Icon(
            warn ? Icons.warning_amber_rounded : Icons.shield_outlined,
            size: 16,
            color: tint,
          ),
          const SizedBox(height: 3),
          Text(
            warn ? 'Tight' : (safe.paydayDetected ? 'Payday' : 'Month end'),
            style: Typo.body(tint, size: 11, weight: FontWeight.w600),
          ),
          Text(
            safe.paydayDetected ? istDateLabel(safe.paydayAt) : '${safe.daysLeft}d left',
            style: Typo.body(skin.textFaint, size: 9.5),
          ),
        ],
      ),
    );
  }
}

class _SafeStat extends StatelessWidget {
  const _SafeStat({
    required this.label,
    required this.value,
    required this.skin,
    this.sub,
    this.onTap,
  });

  final String label;
  final String value;
  final Skin skin;
  final String? sub;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Widget content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(label.toUpperCase(), style: Typo.label(skin.textFaint, size: 9)),
          const SizedBox(height: 1),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(value, style: Typo.num(skin.text, size: 13, weight: FontWeight.w700)),
          ),
          if (sub != null)
            Text(sub!,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Typo.body(skin.textFaint, size: 9.5, height: 1.25)),
        ],
      ),
    );
    if (onTap == null) return content;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: content,
    );
  }
}

/// Subscriptions tab: detected repeating charges, monthly commitment total.
class _SubscriptionsTab extends StatelessWidget {
  const _SubscriptionsTab({
    required this.subscriptions,
    required this.skin,
    required this.state,
    required this.hidden,
    required this.onIgnore,
  });

  final List<Subscription> subscriptions;
  final Skin skin;
  final AppState state;
  final bool hidden;
  final Future<void> Function(Subscription sub) onIgnore;

  @override
  Widget build(BuildContext context) {
    if (subscriptions.isEmpty) {
      return const EmptyState(
        icon: Icons.subscriptions_rounded,
        title: 'No subscriptions detected',
        message:
            'When one merchant charges you a consistent amount month after month — streaming, recharges, premiums — it appears here from your bank and card messages.',
      );
    }
    final double monthly = subscriptions.fold<double>(
        0, (double sum, Subscription s) => sum + s.monthlyEquivalent);
    final double yearly = subscriptions.fold<double>(
        0, (double sum, Subscription s) => sum + s.yearlyEquivalent);
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      children: <Widget>[
        Glass(
          padding: const EdgeInsets.fromLTRB(16, 13, 14, 13),
          glow: skin.accent2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text('MONTHLY COMMITMENTS', style: Typo.label(skin.textFaint)),
              const SizedBox(height: 3),
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: <Widget>[
                  Text(hidden ? kHiddenMoney : money(monthly.round()),
                      style: Typo.hero(skin.text, size: 28)),
                  const SizedBox(width: 6),
                  Text('/ month', style: Typo.body(skin.textDim, size: 12)),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                '${subscriptions.length} ${subscriptions.length == 1 ? 'subscription' : 'subscriptions'} · ${hidden ? kHiddenMoney : money(yearly.round())} a year · next charge ${dueLabel(subscriptions.first.nextAt, nowMs: nowMs)}',
                style: Typo.body(skin.textFaint, size: 11, height: 1.35),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (final Subscription sub in subscriptions)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _SubscriptionCard(
              sub: sub,
              skin: skin,
              state: state,
              hidden: hidden,
              onIgnore: () => onIgnore(sub),
            ),
          ),
      ],
    );
  }
}

class _SubscriptionCard extends StatelessWidget {
  const _SubscriptionCard({
    required this.sub,
    required this.skin,
    required this.state,
    required this.hidden,
    required this.onIgnore,
  });

  final Subscription sub;
  final Skin skin;
  final AppState state;
  final bool hidden;
  final Future<void> Function() onIgnore;

  Future<void> _openLatest(BuildContext context) async {
    final int? id = sub.messageId;
    if (id == null) return;
    final Map<String, Object?>? message = await state.store.liveMessage(id);
    if (!context.mounted || message == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            MessageDetailScreen(state: state, message: message),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Color tint = skin.categoryColor(
      sub.category.isEmpty ? 'transaction' : sub.category,
    );
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final bool late = sub.isLateAt(nowMs);
    final String initial = sub.merchant.isEmpty
        ? '?'
        : sub.merchant.trim()[0].toUpperCase();
    final String amount = hidden
        ? kHiddenMoney
        : money(sub.amount);
    final String per = switch (sub.cycle) {
      BillingCycle.weekly => '/wk',
      BillingCycle.monthly => '/mo',
      BillingCycle.quarterly => '/qtr',
      BillingCycle.halfYearly => '/6mo',
      BillingCycle.yearly => '/yr',
    };
    final String next = late
        ? 'Expected ${dayLabel(sub.nextAt, nowMs: nowMs)}'
        : 'Next ${dayLabel(sub.nextAt, nowMs: nowMs)}';
    return Glass(
      radius: 16,
      padding: const EdgeInsets.fromLTRB(12, 11, 6, 11),
      onTap: () => _openLatest(context),
      child: Row(
        children: <Widget>[
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: tint.withValues(alpha: 0.13),
              border: Border.all(color: tint.withValues(alpha: 0.28)),
            ),
            alignment: Alignment.center,
            child: Text(initial,
                style: Typo.num(tint, size: 14, weight: FontWeight.w700)),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  sub.merchant,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  '${sub.cycle.label} · $next · ${sub.count} charges',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(late ? skin.warning : skin.textFaint, size: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Text(amount, style: Typo.num(skin.text, size: 14, weight: FontWeight.w700)),
              Text(per, style: Typo.body(skin.textFaint, size: 10)),
            ],
          ),
          PopupMenuButton<String>(
            tooltip: 'Subscription options',
            color: skin.surface,
            icon: Icon(Icons.more_vert_rounded, size: 18, color: skin.textFaint),
            onSelected: (String value) {
              if (value == 'ignore') onIgnore();
            },
            itemBuilder: (BuildContext context) => const <PopupMenuEntry<String>>[
              PopupMenuItem<String>(
                value: 'ignore',
                child: Text('Not a subscription'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Trips tab: each upcoming journey as a three-step timeline, with a real
/// departure alarm whose lead time can be changed per trip.
class _TripsTab extends StatelessWidget {
  const _TripsTab({
    required this.trips,
    required this.history,
    required this.bookings,
    required this.showHistory,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final List<Map<String, Object?>> trips;
  final List<Map<String, Object?>> history;
  final List<Map<String, Object?>> bookings;
  final bool showHistory;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  Future<void> _openBookingMessage(BuildContext context, Map<String, Object?> row) async {
    final int? id = ((row['message_id'] ?? row['message_id_ref']) as num?)?.toInt();
    if (id == null) return;
    final Map<String, Object?>? message = await state.store.liveMessage(id);
    if (!context.mounted || message == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            MessageDetailScreen(state: state, message: message),
      ),
    );
  }

  Future<void> _openBookingLink(BuildContext context, String url) async {
    if (url.trim().isEmpty) return;
    try {
      final Uri uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Could not open $url')),
      );
    }
  }

  /// One-off reminder for an undated booking (movie ticket, food order, trip
  /// invoice): quick presets, then a real alarm through the normal reminder
  /// store so it also shows under Bills and survives a reboot.
  Future<void> _remindBooking(BuildContext context, Map<String, Object?> row) async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final DateTime today = DateTime.fromMillisecondsSinceEpoch(now);
    final Map<String, int> options = <String, int>{
      'In 1 hour': now + 3600000,
      'In 3 hours': now + 3 * 3600000,
      'Tomorrow, 9:00 AM':
          DateTime(today.year, today.month, today.day + 1, 9).millisecondsSinceEpoch,
      'In 3 days, 9:00 AM':
          DateTime(today.year, today.month, today.day + 3, 9).millisecondsSinceEpoch,
    };
    final Color accent = bookingColor(skin, '${row['brand'] ?? ''}', '${row['category'] ?? ''}');
    final String? picked = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (BuildContext ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Glass(
            radius: 22,
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 6, 6, 2),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          'Remind me · ${bookingTitle(row)}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(ctx).pop(),
                        icon: Icon(Icons.close_rounded, size: 20, color: skin.textDim),
                      ),
                    ],
                  ),
                ),
                for (final MapEntry<String, int> e in options.entries)
                  ListTile(
                    dense: true,
                    leading: Icon(Icons.alarm_rounded, size: 18, color: accent),
                    title: Text(e.key, style: Typo.body(skin.text, size: 13)),
                    onTap: () => Navigator.of(ctx).pop(e.key),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (picked == null || !context.mounted) return;
    final int at = options[picked]!;
    final int? messageId = ((row['message_id'] ?? row['message_id_ref']) as num?)?.toInt();
    final String title = bookingTitle(row);
    await state.store.addManualReminder(
      title: title.length > 120 ? title.substring(0, 120) : title,
      dueAt: at,
      kind: 'custom',
      notes: 'From SMS · ${row['sender'] ?? ''}',
      messageId: messageId,
      // Ring at the chosen time itself, not a day before it.
      leadMinutes: 0,
    );
    await state.scheduleReminders();
    await onChanged();
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text('Reminder set for ${istDateTimeLabel(at)}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<Map<String, Object?>> past = showHistory ? history : const <Map<String, Object?>>[];
    if (trips.isEmpty && bookings.isEmpty && past.isEmpty) {
      return EmptyState(
        icon: Icons.route_rounded,
        title: 'No trips tracked',
        message: history.isEmpty
            ? 'Train, flight, bus, movie and event booking messages appear here — journeys as a timeline with a departure alarm, and BookMyShow, RedBus, District and other bookings as booking cards.'
            : '${history.length} completed ${history.length == 1 ? 'journey is' : 'journeys are'} in History — tap the clock button above to view.',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      children: <Widget>[
        if (trips.isEmpty && bookings.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
            child: Text(
              history.isEmpty
                  ? 'Nothing upcoming.'
                  : 'Nothing upcoming · ${history.length} completed ${history.length == 1 ? 'journey' : 'journeys'} in History. Tap the clock button to view.',
              style: Typo.body(skin.textFaint, size: 11.5, height: 1.35),
            ),
          ),
        for (final Map<String, Object?> row in trips)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _TripCard(
              row: row,
              skin: skin,
              state: state,
              onChanged: onChanged,
            ),
          ),
        if (bookings.isNotEmpty) ...<Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 6, 2, 8),
            child: Row(
              children: <Widget>[
                Text('BOOKINGS & OUTINGS', style: Typo.label(skin.textFaint, size: 10.5)),
                const SizedBox(width: 8),
                Text('${bookings.length}', style: Typo.num(skin.textFaint, size: 10.5)),
              ],
            ),
          ),
          for (final Map<String, Object?> row in bookings)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: BookingCard(
                row: row,
                skin: skin,
                onViewSms: () => _openBookingMessage(context, row),
                onOpen: '${row['url'] ?? ''}'.trim().isEmpty
                    ? null
                    : () => _openBookingLink(context, '${row['url']}'),
                onRemind: () => _remindBooking(context, row),
              ),
            ),
        ],
        if (past.isNotEmpty) ...<Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 6, 2, 8),
            child: Row(
              children: <Widget>[
                Text('HISTORY', style: Typo.label(skin.textFaint, size: 10.5)),
                const SizedBox(width: 8),
                Text('${past.length}', style: Typo.num(skin.textFaint, size: 10.5)),
              ],
            ),
          ),
          for (final Map<String, Object?> row in past)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _TripCard(
                row: row,
                skin: skin,
                state: state,
                onChanged: onChanged,
              ),
            ),
        ],
      ],
    );
  }
}

/// One labelled ticket fact on a trip card ("Class 3A", "Coach B5", "Seat 11").
class _TripFactChip extends StatelessWidget {
  const _TripFactChip({required this.text, required this.color, required this.skin});

  final String text;
  final Color color;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: color.withValues(alpha: 0.26)),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Typo.body(skin.text, size: 10.5, weight: FontWeight.w500, height: 1.2),
      ),
    );
  }
}

class _TripCard extends StatelessWidget {
  const _TripCard({
    required this.row,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  int get _id => (row['id']! as num).toInt();

  String? get _pnr {
    final String ref = '${row['ref_no'] ?? ''}'.trim();
    if (ref.isNotEmpty) return ref;
    return extractPnr('${row['notes'] ?? ''}') ??
        extractPnr('${row['title'] ?? ''}');
  }

  Future<void> _setLead(BuildContext context, int minutes) async {
    final int? due = (row['due_at'] as num?)?.toInt();
    await state.store.updateReminder(_id, leadMinutes: minutes);
    await state.scheduleReminders();
    await onChanged();
    if (!context.mounted || due == null) return;
    final int alarmAt = tripAlarmAt(due, minutes);
    final String message = alarmAt > DateTime.now().millisecondsSinceEpoch
        ? 'Departure alarm set: ${istDateTimeLabel(alarmAt)} (${tripLeadLabel(minutes)})'
        : 'Departure is close — the alert will ring shortly.';
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _copyPnr(BuildContext context) async {
    final String? pnr = _pnr;
    if (pnr == null) return;
    await Clipboard.setData(ClipboardData(text: pnr));
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('PNR $pnr copied')),
    );
  }

  Future<void> _openPnr(BuildContext context) async {
    final String? pnr = _pnr;
    if (pnr == null) return;
    await Clipboard.setData(ClipboardData(text: pnr));
    final Uri uri = Uri.parse(pnrEnquiryUrl(pnr));
    try {
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('Could not open the browser — PNR $pnr copied')),
    );
  }

  Future<void> _shareTrip(BuildContext context) async {
    final int? due = (row['due_at'] as num?)?.toInt();
    final String? pnr = _pnr;
    final List<String> lines = <String>[
      '${row['title'] ?? 'Trip'}',
      if (pnr != null) 'PNR $pnr',
      ...travelDetailBits(row),
      if (due != null) 'Departs ${istDateTimeLabel(due)}',
    ];
    await state.bridge.shareText(lines.join('\n'), subject: 'Trip details');
  }

  Future<void> _openSource(BuildContext context) async {
    final int? messageId = (row['message_id'] as num?)?.toInt();
    if (!reminderHasSource(messageId)) return;
    final Map<String, Object?>? message =
        await state.store.liveMessage(messageId!);
    if (!context.mounted || message == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            MessageDetailScreen(state: state, message: message),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final int? due = (row['due_at'] as num?)?.toInt();
    final String title = '${row['title'] ?? 'Trip'}';
    final int lead = ((row['lead_minutes'] as num?)?.toInt() ?? 1440);
    final int received = ((row['received_at'] as num?) ??
            (row['created_at'] as num?) ??
            0)
        .toInt();
    // A journey whose time has passed belongs to History. It is drawn as a
    // completed timeline with no alarm picker — nagging about a departure weeks
    // ago is exactly the noise the owner asked to remove.
    final bool past = tripIsHistory(row, nowMs: nowMs);
    final bool upcoming = !past && due != null && due > nowMs;
    final Color accent =
        past ? skin.textFaint : (upcoming ? skin.warning : skin.textFaint);
    // Every ticket detail, explicitly labelled (Class · Coach · Seat · Board ·
    // Train · route · Chart), so a coach code like S1/B5 is never mistaken for
    // a seat number.
    final List<String> facts = travelDetailBits(row);
    final int? alarmAt = due == null ? null : tripAlarmAt(due, lead);
    final String alarmText = alarmAt == null
        ? 'No departure time found in the message'
        : alarmAt > nowMs
            ? 'Rings ${istDateTimeLabel(alarmAt)} · ${tripLeadLabel(lead)}'
            : 'Departure is close — the alert rings shortly.';
    final String? pnr = _pnr;

    final Widget booked = _TimelineStep(
      skin: skin,
      color: past ? skin.textFaint : skin.positive,
      done: true,
      title: 'BOOKED',
      subtitle: received > 0
          ? 'Confirmed in SMS · ${istDateLabel(received)}'
          : 'From your messages',
    );
    // The step the traveller is waiting on is marked NEXT with a filled ring, so
    // the timeline says where the journey stands instead of drawing three equally
    // hollow circles. A completed journey shows all three steps ticked.
    final Widget departs = due == null
        ? const SizedBox.shrink()
        : _TimelineStep(
            skin: skin,
            color: past ? skin.textFaint : accent,
            done: past,
            current: !past,
            last: past,
            title: 'DEPARTS',
            subtitle: '${istDateTimeLabel(due)} · ${travelCountdown(due, nowMs: nowMs)}',
          );
    final Widget finalStep = past
        ? _TimelineStep(
            skin: skin,
            color: skin.positive,
            done: true,
            last: true,
            title: 'JOURNEY COMPLETED',
            subtitle: due != null
                ? 'Journey date ${istDateLabel(due)} · moved to History'
                : 'Moved to History',
          )
        : const SizedBox.shrink();

    return Glass(
      radius: 18,
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 10),
      borderColor: upcoming ? skin.warning.withValues(alpha: 0.28) : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  color: accent.withValues(alpha: 0.12),
                ),
                child: Icon(Icons.train_rounded, size: 17, color: accent),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(past ? skin.textDim : skin.text, size: 14,
                            weight: FontWeight.w600, height: 1.25)),
                    if (facts.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          for (final String fact in facts)
                            _TripFactChip(
                              text: fact,
                              color: past ? skin.textFaint : accent,
                              skin: skin,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (past)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: skin.positive.withValues(alpha: 0.10),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: skin.positive.withValues(alpha: 0.28)),
                  ),
                  child: Text(
                    'Journey completed',
                    style: Typo.body(skin.positive, size: 10, weight: FontWeight.w600),
                  ),
                )
              else if (due != null)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: accent.withValues(alpha: 0.30)),
                  ),
                  child: Text(
                    upcoming ? travelCountdown(due, nowMs: nowMs) : 'upcoming',
                    style: Typo.body(accent, size: 10.5, weight: FontWeight.w600),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          booked,
          if (due != null) departs,
          if (past) finalStep,
          if (!past && due != null)
            _AlarmPanel(
              skin: skin,
              text: alarmText,
              chips: <Widget>[
                for (final int m in kTripLeadChoices)
                  _LeadChip(
                    key: ValueKey<String>('trip-lead-$_id-$m'),
                    label: m == 1440
                        ? '1 day'
                        : m == 60
                            ? '1 hr'
                            : '${m ~/ 60} hrs',
                    selected: lead == m,
                    skin: skin,
                    onTap: () => _setLead(context, m),
                  ),
              ],
            ),
          if (pnr != null) ...<Widget>[
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: () async {
                    final bool sent = await requestPnrStatus(context, state, row);
                    if (sent) await onChanged();
                  },
                  icon: Icon(Icons.sync_rounded, size: 15, color: accent),
                  label: Text(
                    'PNR Status',
                    style: Typo.body(accent, size: 12, weight: FontWeight.w700),
                  ),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(0, 36),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    side: BorderSide(color: accent.withValues(alpha: 0.55)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (bookingStatusOf(row) != null)
                        Text(
                          'Booking status: ${bookingStatusOf(row)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.body(skin.textDim, size: 10.5, height: 1.3)
                              .copyWith(fontStyle: FontStyle.italic),
                        ),
                      if ((row['pnr_checked_at'] as num?) != null)
                        Text(
                          pnrCheckedLabel((row['pnr_checked_at'] as num).toInt()),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.body(skin.textFaint, size: 10.5, height: 1.3)
                              .copyWith(fontStyle: FontStyle.italic),
                        )
                      else
                        Text(
                          'Tap to fetch live PNR status via SMS to 139',
                          maxLines: 2,
                          style: Typo.body(skin.textFaint, size: 10.5, height: 1.3)
                              .copyWith(fontStyle: FontStyle.italic),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 2),
          Row(
            children: <Widget>[
              if (pnr != null)
                TextButton.icon(
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 30),
                  ),
                  onPressed: () => _copyPnr(context),
                  icon: Icon(Icons.copy_rounded, size: 13, color: skin.textDim),
                  label: Text('PNR $pnr',
                      style: Typo.code(skin.textDim, size: 11, weight: FontWeight.w500)),
                ),
              if (pnr != null)
                IconButton(
                  tooltip: 'Open PNR status in browser',
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 30),
                  icon: Icon(Icons.open_in_new_rounded, size: 14, color: skin.accent),
                  onPressed: () => _openPnr(context),
                ),
              const Spacer(),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 30),
                ),
                onPressed: () => _shareTrip(context),
                child: Text('Share',
                    style: Typo.body(skin.textDim, size: 11.5, weight: FontWeight.w600)),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 30),
                ),
                onPressed: () => _openSource(context),
                child: Text('View SMS',
                    style: Typo.body(skin.accent, size: 11.5, weight: FontWeight.w600)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TimelineStep extends StatelessWidget {
  const _TimelineStep({
    required this.skin,
    required this.color,
    required this.title,
    required this.subtitle,
    this.done = false,
    this.current = false,
    this.last = false,
  });

  final Skin skin;
  final Color color;
  final String title;
  final String subtitle;
  final bool done;

  /// The next step the journey is waiting on ("NEXT").
  final bool current;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final Widget marker;
    if (done) {
      marker = Icon(Icons.check_circle_rounded, size: 15, color: color);
    } else if (current) {
      marker = Container(
        width: 15,
        height: 15,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 2),
          boxShadow: <BoxShadow>[
            BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 8),
          ],
        ),
        child: Center(
          child: Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
        ),
      );
    } else {
      marker = Container(
        width: 11,
        height: 11,
        margin: const EdgeInsets.only(top: 2),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color.withValues(alpha: 0.45), width: 1.6),
        ),
      );
    }
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 16,
            child: Column(
              children: <Widget>[
                const SizedBox(height: 1),
                marker,
                if (!last)
                  Expanded(
                    child: Container(
                      width: 1.6,
                      margin: const EdgeInsets.only(top: 2),
                      color: skin.line,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(bottom: last ? 0 : 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Text(title, style: Typo.label(color, size: 9.5)),
                      if (current) ...<Widget>[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(5),
                            border: Border.all(color: color.withValues(alpha: 0.35)),
                          ),
                          child: Text('NEXT',
                              style: Typo.label(color, size: 8.5)),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(
                    subtitle,
                    style: Typo.body(
                      current ? skin.text : skin.textDim,
                      size: 11.5,
                      height: 1.35,
                      weight: current ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The departure-alarm setting under an upcoming trip's timeline. Drawn as its
/// own panel rather than a third timeline stage: it is a control for the NEXT
/// step, not a stage the journey has already reached.
class _AlarmPanel extends StatelessWidget {
  const _AlarmPanel({required this.skin, required this.text, required this.chips});

  final Skin skin;
  final String text;
  final List<Widget> chips;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 2, bottom: 2),
      padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
      decoration: BoxDecoration(
        color: skin.accent.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: skin.accent.withValues(alpha: 0.18)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.alarm_rounded, size: 14, color: skin.accent),
              const SizedBox(width: 6),
              Text('DEPARTURE ALARM', style: Typo.label(skin.accent, size: 9.5)),
            ],
          ),
          const SizedBox(height: 3),
          Text(text, style: Typo.body(skin.textDim, size: 11.5, height: 1.35)),
          const SizedBox(height: 7),
          Wrap(spacing: 6, runSpacing: 6, children: chips),
        ],
      ),
    );
  }
}

class _LeadChip extends StatelessWidget {
  const _LeadChip({
    super.key,
    required this.label,
    required this.selected,
    required this.skin,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          color: selected
              ? skin.accent.withValues(alpha: 0.16)
              : skin.surface.withValues(alpha: 0.6),
          border: Border.all(
            color: selected ? skin.accent.withValues(alpha: 0.55) : skin.line,
          ),
        ),
        child: Text(
          label,
          style: Typo.body(
            selected ? skin.accent : skin.textDim,
            size: 11,
            weight: FontWeight.w600,
            height: 1.1,
          ),
        ),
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
                    if ('${row['notes'] ?? ''}'.trim().isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        '${row['notes']}'.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(skin.textFaint, size: 10.5, height: 1.35),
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
                      if ('${row['coach'] ?? ''}'.trim().isNotEmpty)
                        Text(
                          'Coach ${row['coach']}',
                          style: Typo.body(tint, size: 10, weight: FontWeight.w600),
                        ),
                      if ('${row['seat'] ?? ''}'.trim().isNotEmpty)
                        Text(
                          'Seat ${row['seat']}',
                          style: Typo.num(tint, size: 11.5, weight: FontWeight.w700),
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
                        final TextEditingController n = TextEditingController(
                            text: (row['notes'] as String?) ?? '');
                        final bool? ok = await showDialog<bool>(
                          context: context,
                          builder: (BuildContext ctx) => AlertDialog(
                            title: const Text('Edit reminder'),
                            content: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                TextField(
                                  controller: c,
                                  autofocus: true,
                                  decoration: const InputDecoration(labelText: 'Reminder name'),
                                ),
                                const SizedBox(height: 10),
                                TextField(
                                  controller: n,
                                  minLines: 2,
                                  maxLines: 4,
                                  decoration: const InputDecoration(labelText: 'Notes'),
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
                        if (ok == true && c.text.trim().isNotEmpty) {
                          await state.store.updateReminder(
                            id,
                            title: c.text.trim(),
                            notes: n.text.trim(),
                          );
                          await onChanged();
                        }
                        c.dispose();
                        n.dispose();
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
    required this.history,
    required this.showHistory,
    required this.skin,
    required this.state,
    required this.onChanged,
  });

  /// Parcels still worth waiting for.
  final List<Map<String, Object?>> parcels;

  /// Delivered parcels and ones with no courier update for days.
  final List<Map<String, Object?>> history;
  final bool showHistory;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;

  @override
  Widget build(BuildContext context) {
    final List<Map<String, Object?>> past =
        showHistory ? history : const <Map<String, Object?>>[];
    if (parcels.isEmpty && past.isEmpty) {
      return EmptyState(
        icon: Icons.local_shipping_rounded,
        title: 'No parcels on the way',
        message: history.isEmpty
            ? 'Courier messages become parcel cards here, with the newest status the courier reported.'
            : '${history.length} old ${history.length == 1 ? 'delivery is' : 'deliveries are'} in History — tap the clock button above to view.',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
      children: <Widget>[
        if (parcels.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 2, 2, 10),
            child: Text(
              history.isEmpty
                  ? 'Nothing on the way.'
                  : 'Nothing on the way · ${history.length} old ${history.length == 1 ? 'delivery is' : 'deliveries are'} in History. Tap the clock button to view.',
              style: Typo.body(skin.textFaint, size: 11.5, height: 1.35),
            ),
          ),
        for (int i = 0; i < parcels.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _ParcelCard(
              parcel: parcels[i],
              skin: skin,
              state: state,
              onChanged: onChanged,
              index: i,
            ),
          ),
        if (past.isNotEmpty) ...<Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 6, 2, 8),
            child: Row(
              children: <Widget>[
                Text('HISTORY', style: Typo.label(skin.textFaint, size: 10.5)),
                const SizedBox(width: 8),
                Text('${past.length}', style: Typo.num(skin.textFaint, size: 10.5)),
              ],
            ),
          ),
          for (int i = 0; i < past.length; i++)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _ParcelCard(
                parcel: past[i],
                skin: skin,
                state: state,
                onChanged: onChanged,
                index: i,
                past: true,
              ),
            ),
        ],
      ],
    );
  }
}

class _ParcelCard extends StatelessWidget {
  const _ParcelCard({
    required this.parcel,
    required this.skin,
    required this.state,
    required this.onChanged,
    required this.index,
    this.past = false,
  });

  final Map<String, Object?> parcel;
  final Skin skin;
  final AppState state;
  final Future<void> Function() onChanged;
  final int index;
  final bool past;

  @override
  Widget build(BuildContext context) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final String status = (parcel['status'] as String?) ?? 'in_transit';
    final int step = parcelStageIndex(status);
    final String stageText = parcelStageCaption(status);
    final bool delivered = status == 'delivered';
    final int? eta = (parcel['eta'] as num?)?.toInt();
    final int? tracking = (parcel['id'] as num?)?.toInt();
    final int lastUpdate = (parcel['last_update_at'] as num?)?.toInt() ?? 0;
    final int staleDays = lastUpdate > 0 ? (nowMs - lastUpdate) ~/ kTrackerDayMs : 0;
    final String ageLabel = parcelAgeLabel(parcel, nowMs: nowMs);
    final Color chipTint =
        delivered ? skin.positive : (past ? skin.textFaint : skin.accent2);
    final String chipLabel = past && !delivered
        ? (staleDays > 0 ? 'no update for $staleDays d' : 'in history')
        : status.replaceAll('_', ' ');
    final Color dotColor = delivered
        ? skin.positive
        : (past ? skin.textFaint : skin.accent);

    return Stagger(
      index: index,
      child: Glass(
        radius: 18,
        padding: const EdgeInsets.all(16),
        borderColor: delivered && !past ? skin.positive.withValues(alpha: 0.3) : null,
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
                    style: Typo.body(past ? skin.textDim : skin.text, size: 14.5,
                        weight: FontWeight.w600),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(6),
                    color: chipTint.withValues(alpha: 0.12),
                  ),
                  child: Text(
                    chipLabel,
                    style: Typo.body(chipTint, size: 10.5, weight: FontWeight.w600, height: 1.15),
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
                if ((parcel['order_id'] as String?)?.isNotEmpty == true)
                  'Order ${parcel['order_id']}',
              ].join('  ·  '),
              style: Typo.code(skin.textFaint, size: 11, weight: FontWeight.w400),
            ),
            if ((parcel['item_name'] as String?)?.trim().isNotEmpty == true ||
                parcel['cod_amount'] != null) ...<Widget>[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: <Widget>[
                  if ((parcel['item_name'] as String?)?.trim().isNotEmpty == true)
                    Text(
                      '${parcel['item_name']}'.trim(),
                      style: Typo.body(skin.textDim, size: 11.5, height: 1.3),
                    ),
                  if (parcel['cod_amount'] != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(6),
                        color: skin.warning.withValues(alpha: 0.12),
                      ),
                      child: Text(
                        'COD ${money((parcel['cod_amount'] as num).toDouble())}',
                        style: Typo.body(skin.warning, size: 10.5,
                            weight: FontWeight.w600),
                      ),
                    ),
                ],
              ),
            ],
            if ((parcel['agent_phone'] as String?)?.trim().isNotEmpty == true ||
                (parcel['tracking_url'] as String?)?.trim().isNotEmpty == true) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: <Widget>[
                  if ((parcel['agent_phone'] as String?)?.trim().isNotEmpty == true)
                    OutlinedButton.icon(
                      onPressed: () =>
                          state.bridge.dialNumber('${parcel['agent_phone']}'.trim()),
                      icon: const Icon(Icons.call_outlined, size: 13),
                      label: Text('Call agent ${parcel['agent_phone']}',
                          style: const TextStyle(fontSize: 11)),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  if ((parcel['tracking_url'] as String?)?.trim().isNotEmpty == true)
                    OutlinedButton.icon(
                      onPressed: () async {
                        final Uri? uri = Uri.tryParse('${parcel['tracking_url']}'.trim());
                        if (uri != null && await canLaunchUrl(uri)) {
                          await launchUrl(uri, mode: LaunchMode.externalApplication);
                        }
                      },
                      icon: const Icon(Icons.open_in_new_rounded, size: 13),
                      label: const Text('Track parcel',
                          style: TextStyle(fontSize: 11)),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                ],
              ),
            ],
            if (past && !delivered && ageLabel.isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                '$ageLabel · moved to History',
                style: Typo.body(skin.textFaint, size: 10.5),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    stageText,
                    style: Typo.body(
                      past ? skin.textDim : (delivered ? skin.positive : skin.accent),
                      size: 11.5,
                      weight: FontWeight.w600,
                    ),
                  ),
                ),
                if (eta != null && !delivered && !past) ...<Widget>[
                  Text('ETA ${dayLabel(eta)}', style: Typo.body(skin.textDim, size: 10.5)),
                ],
                if (!past && !delivered && tracking != null)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.done_rounded, size: 16, color: skin.textFaint),
                    tooltip: 'Mark delivered',
                    onPressed: () async {
                      await state.store.setDeliveryDelivered(tracking);
                      await onChanged();
                    },
                  ),
                if (tracking != null)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    icon: Icon(Icons.close_rounded, size: 15, color: skin.textFaint),
                    tooltip: 'Dismiss this parcel',
                    onPressed: () async {
                      await state.store.setDeliveryDismissed(tracking, dismissed: true);
                      await onChanged();
                      if (!context.mounted) return;
                      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
                        SnackBar(
                          content: const Text('Parcel hidden'),
                          action: SnackBarAction(
                            label: 'Undo',
                            onPressed: () async {
                              await state.store
                                  .setDeliveryDismissed(tracking, dismissed: false);
                              await onChanged();
                            },
                          ),
                        ),
                      );
                    },
                  ),
              ],
            ),
            const SizedBox(height: 10),
            // Five labelled stages: completed stages carry a tick, the current
            // stage is a filled ring with a bold label, future stages are dim.
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                for (int i = 0; i < kParcelStages.length; i++)
                  Expanded(
                    child: Column(
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Container(
                                height: 2,
                                color: i == 0
                                    ? Colors.transparent
                                    : (i <= step ? dotColor : skin.line),
                              ),
                            ),
                            _ParcelStageMarker(
                              index: i,
                              step: step,
                              color: dotColor,
                              skin: skin,
                              past: past,
                            ),
                            Expanded(
                              child: Container(
                                height: 2,
                                color: i == kParcelStages.length - 1
                                    ? Colors.transparent
                                    : (i < step ? dotColor : skin.line),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          kParcelStages[i],
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          style: Typo.body(
                            i == step
                                ? (past ? skin.textDim : (delivered ? skin.positive : skin.accent))
                                : (i < step ? skin.textDim : skin.textFaint),
                            size: 8.8,
                            weight: i == step ? FontWeight.w700 : FontWeight.w500,
                            height: 1.15,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}


class _ParcelStageMarker extends StatelessWidget {
  const _ParcelStageMarker({
    required this.index,
    required this.step,
    required this.color,
    required this.skin,
    required this.past,
  });

  final int index;
  final int step;
  final Color color;
  final Skin skin;
  final bool past;

  @override
  Widget build(BuildContext context) {
    if (index < step) {
      return Container(
        width: 14,
        height: 14,
        decoration: BoxDecoration(shape: BoxShape.circle, color: color),
        child: Icon(Icons.check_rounded, size: 10, color: skin.bg),
      );
    }
    if (index == step) {
      return Container(
        width: 17,
        height: 17,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(color: color, width: 2),
          boxShadow: past
              ? null
              : <BoxShadow>[BoxShadow(color: color.withValues(alpha: 0.45), blurRadius: 8)],
        ),
        child: Center(
          child: Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
        ),
      );
    }
    return Container(
      width: 10,
      height: 10,
      margin: const EdgeInsets.symmetric(vertical: 2),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: skin.bg,
        border: Border.all(color: skin.line, width: 1.8),
      ),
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
