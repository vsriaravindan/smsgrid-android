/// Inbox: the newest-first message list, and the message detail view.
///
/// The owner asked for the smart order to be removed entirely. The list is
/// strictly reverse chronology, grouped by calendar day; runs of consecutive
/// messages from one sender are still collapsed.
library;

import 'dart:async';

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../core/extract.dart' show Reminder, extractReminder;
import '../core/jio_data.dart';
import '../core/rail_stations.dart' show railStationName;
import '../core/links.dart';
import '../core/rules.dart';
import '../core/sort.dart' as sort;
import '../data/store.dart';
import 'booking_widgets.dart';
import 'compose_screen.dart';
import 'design.dart';
import 'format.dart';
import 'pnr_status.dart';
import 'sender_thread_screen.dart';
import 'shell.dart';

class InboxScreen extends StatefulWidget {
  const InboxScreen({super.key, required this.state});

  final AppState state;

  @override
  State<InboxScreen> createState() => _InboxScreenState();
}

class _InboxScreenState extends State<InboxScreen> {
  final TextEditingController _search = TextEditingController();
  final ScrollController _scroll = ScrollController();

  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  Map<String, int> _counts = <String, int>{};
  int _total = 0;
  int _offset = 0;

  /// How many messages sit in the archive, for the Archived pill's badge.
  int _archivedTotal = 0;
  bool _loading = true;
  int _seenVersion = 0;

  /// Ids under selection. Empty means normal browsing.
  final Set<int> _selected = <int>{};
  bool get _selecting => _selected.isNotEmpty;

  /// Live one-time codes, surfaced in the inbox so a code is one tap away instead
  /// of living behind a tab of its own.
  List<Map<String, Object?>> _codes = <Map<String, Object?>>[];
  List<Map<String, Object?>> _travel = <Map<String, Object?>>[];
  List<Map<String, Object?>> _departed = <Map<String, Object?>>[];
  List<Map<String, Object?>> _bookings = <Map<String, Object?>>[];
  List<Map<String, Object?>> _pinned = <Map<String, Object?>>[];
  int _blockedTotal = 0;
  JioDataSummary _jio = const JioDataSummary.empty();
  bool _loadingMore = false;
  String? _error;
  String _category = 'all';
  String _query = '';
  Timer? _debounce;
  bool _searchOpen = false;

  // Search filters layered over the query: date window and amount window.
  int? _sinceMs;
  int? _untilMs;
  double? _minAmount;
  double? _maxAmount;
  bool get _hasFilters =>
      _sinceMs != null ||
      _untilMs != null ||
      _minAmount != null ||
      _maxAmount != null;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    widget.state.addListener(_onStateChanged);
    _seenVersion = widget.state.dataVersion;
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    widget.state.removeListener(_onStateChanged);
    _search.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    // New messages arrived: refresh in place, without the first-load spinner.
    if (widget.state.dataVersion != _seenVersion) {
      _seenVersion = widget.state.dataVersion;
      _load(silent: true);
      return;
    }
    setState(() {});
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final double remaining = _scroll.position.maxScrollExtent - _scroll.position.pixels;
    if (remaining < 480 && !_loadingMore && _rows.length < _total) {
      _loadMore();
    }
  }

  int get _pageSize => kDefaultPageSize;

  /// Reload the list.
  ///
  /// [silent] keeps the current rows on screen while the query runs. Coming back
  /// from a message, or a new SMS landing, must not look like a cold start — the
  /// list is already there and only needs updating.
  Future<void> _load({bool silent = false}) async {
    if (silent) {
      if (_loading) return;
    } else {
      setState(() => _loading = true);
    }
    try {
      final bool archived = _category == 'archived';
      final bool blockedOnly = _category == 'blocked';
      final bool unreadOnly = _category == 'unread';
      final String? category =
          (_category == 'starred' || archived || blockedOnly || unreadOnly)
              ? null
              : _category;
      final bool? starred = _category == 'starred' ? true : null;
      final bool? unread = unreadOnly ? true : null;
      final String? query = _query.trim().isEmpty ? null : _query.trim();
      final List<Map<String, Object?>> rows = await widget.state.store.messages(
        category: category,
        unread: unread,
        starred: starred,
        search: query,
        limit: _pageSize,
        offset: 0,
        archived: archived,
        blockedOnly: blockedOnly,
        sinceMs: _sinceMs,
        untilMs: _untilMs,
        minAmount: _minAmount,
        maxAmount: _maxAmount,
      );
      final int total = await widget.state.store.messageTotal(
        category: category,
        unread: unread,
        starred: starred,
        search: query,
        archived: archived,
        blockedOnly: blockedOnly,
        sinceMs: _sinceMs,
        untilMs: _untilMs,
        minAmount: _minAmount,
        maxAmount: _maxAmount,
      );
      final int archivedTotal = await widget.state.store.messageCount(archived: true);
      final int blockedTotal = await widget.state.store.blockedMessageCount();
      final Map<String, int> counts =
          await widget.state.store.countsByCategory(search: query);
      if (!mounted) return;
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      final List<Map<String, Object?>> codes =
          await widget.state.store.activeCodes(nowMs: nowMs);
      final List<Map<String, Object?>> travel =
          await widget.state.store.upcomingTravel(nowMs: nowMs);
      final List<Map<String, Object?>> departedRaw =
          await widget.state.store.recentlyDepartedTravel(nowMs: nowMs);
      final List<Map<String, Object?>> departed =
          await _visibleDepartedGreeting(departedRaw);
      final List<Map<String, Object?>> bookings =
          await widget.state.store.bookingsWithSource();
      final List<Map<String, Object?>> pinned =
          await widget.state.store.pinnedThreads();
      final List<Map<String, Object?>> jioRows =
          await widget.state.store.jioDataMessages();
      final JioDataSummary jio = jioSummaryFromRows(jioRows, nowMs: nowMs);
      if (!mounted) return;
      setState(() {
        _codes = codes;
        _travel = travel;
        _departed = departed;
        _bookings = bookings;
        _pinned = pinned;
        _jio = jio;
        _rows = rows;
        _total = total;
        _offset = rows.length;
        _counts = counts;
        _archivedTotal = archivedTotal;
        _blockedTotal = blockedTotal;
        _error = null;
        _loading = false;
      });
      _resolveNames(rows);
    } catch (error) {
      if (!mounted) return;
      // A database failure is not an empty inbox. Swallowing it and showing "No
      // messages yet" told the user their phone had no texts, which is a worse
      // lie than an error they can retry.
      setState(() {
        _error = error.toString();
        _loading = false;
      });
    }
  }

  /// The latest recently departed journey, unless its greeting was dismissed.
  Future<List<Map<String, Object?>>> _visibleDepartedGreeting(
    List<Map<String, Object?>> recent,
  ) async {
    if (recent.isEmpty) return const <Map<String, Object?>>[];
    final Map<String, Object?> latest = recent.first;
    final int id = ((latest['id'] as num?) ?? 0).toInt();
    if (id > 0) {
      final String? dismissed = await widget.state.store
          .getSetting('$kJourneyGreetingDismissedPrefix$id');
      if (dismissed == '1') return const <Map<String, Object?>>[];
    }
    return <Map<String, Object?>>[latest];
  }

  Future<void> _dismissJourneyGreeting(int id) async {
    if (id > 0) {
      try {
        await widget.state.store
            .setSetting('$kJourneyGreetingDismissedPrefix$id', '1');
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() => _departed = <Map<String, Object?>>[]);
  }

  /// Called when the live departure timer reaches zero while the inbox is open:
  /// reload so the upcoming ticket becomes the warm post-journey card.
  void _onJourneyDeparted() {
    if (!mounted) return;
    unawaited(_load(silent: true));
  }

  Future<void> _loadMore() async {
    setState(() => _loadingMore = true);
    try {
      final bool archived = _category == 'archived';
      final bool blockedOnly = _category == 'blocked';
      final bool unreadOnly = _category == 'unread';
      final String? category =
          (_category == 'starred' || archived || blockedOnly || unreadOnly)
              ? null
              : _category;
      final bool? starred = _category == 'starred' ? true : null;
      final bool? unread = unreadOnly ? true : null;
      final String? query = _query.trim().isEmpty ? null : _query.trim();
      final List<Map<String, Object?>> next = await widget.state.store.messages(
        category: category,
        unread: unread,
        starred: starred,
        search: query,
        limit: _pageSize,
        offset: _offset,
        archived: archived,
        blockedOnly: blockedOnly,
        sinceMs: _sinceMs,
        untilMs: _untilMs,
        minAmount: _minAmount,
        maxAmount: _maxAmount,
      );
      if (!mounted) return;
      setState(() {
        _rows = <Map<String, Object?>>[..._rows, ...next];
        _offset += next.length;
        _loadingMore = false;
      });
      _resolveNames(next);
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
    }
  }

  String _filterSummary() {
    final List<String> bits = <String>[];
    if (_sinceMs != null) bits.add('since ${dayLabel(_sinceMs!)}');
    if (_untilMs != null) bits.add('before ${dayLabel(_untilMs!)}');
    if (_minAmount != null) bits.add('at least ${money(_minAmount!)}');
    if (_maxAmount != null) bits.add('at most ${money(_maxAmount!)}');
    return bits.isEmpty ? 'Filters active' : 'Filtered · ${bits.join(' · ')}';
  }

  Future<void> _openFilters() async {
    int? since = _sinceMs;
    int? until = _untilMs;
    final TextEditingController minC = TextEditingController(
      text: _minAmount == null ? '' : '${_minAmount!.round()}',
    );
    final TextEditingController maxC = TextEditingController(
      text: _maxAmount == null ? '' : '${_maxAmount!.round()}',
    );
    final bool? applied = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext ctx) {
        final Skin skin = SkinScope.of(ctx);
        return Padding(
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
          ),
          child: StatefulBuilder(
            builder: (BuildContext ctx, StateSetter setInner) {
              final int now = DateTime.now().millisecondsSinceEpoch;
              final DateTime today = DateTime.now();
              final int todayStart =
                  DateTime(today.year, today.month, today.day).millisecondsSinceEpoch;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text('Filter messages', style: Typo.title(skin.text, size: 17)),
                  const SizedBox(height: 10),
                  Text('Received', style: Typo.label(skin.textFaint)),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    children: <Widget>[
                      for (final (String label, int? at) in <(String, int?)>[
                        ('Any time', null),
                        ('Today', todayStart),
                        ('7 days', now - 7 * 86400000),
                        ('30 days', now - 30 * 86400000),
                        ('This year',
                            DateTime(today.year, 1, 1).millisecondsSinceEpoch),
                      ])
                        ChoiceChip(
                          label: Text(label, style: const TextStyle(fontSize: 11)),
                          selected: at == null
                              ? since == null
                              : (since != null && (since! - at).abs() < 60000),
                          onSelected: (_) => setInner(() => since = at),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text('Amount (only messages with a parsed payment)',
                      style: Typo.label(skin.textFaint)),
                  const SizedBox(height: 6),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: minC,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'At least ₹',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: maxC,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'At most ₹',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: <Widget>[
                      TextButton(
                        onPressed: () {
                          minC.clear();
                          maxC.clear();
                          setInner(() {
                            since = null;
                            until = null;
                          });
                        },
                        child: const Text('Reset'),
                      ),
                      const Spacer(),
                      FilledButton(
                        onPressed: () => Navigator.of(ctx).pop(true),
                        child: const Text('Apply'),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
        );
      },
    );
    if (applied != true) {
      minC.dispose();
      maxC.dispose();
      return;
    }
    // Reset and Apply both pop true; distinguish by whether the sheet cleared
    // the fields? Use the values currently in the controllers if valid; Reset
    // leaves them intact, so reset through a dedicated action instead.
    double? minA = double.tryParse(minC.text.trim());
    double? maxA = double.tryParse(maxC.text.trim());
    setState(() {
      _sinceMs = since;
      _untilMs = until;
      _minAmount = minA;
      _maxAmount = maxA;
    });
    minC.dispose();
    maxC.dispose();
    await _load(silent: true);
  }

  void _onQueryChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 220), () {
      setState(() => _query = value);
      _load();
    });
  }

  Future<void> _open(Map<String, Object?> row) async {
    // Open at once. Marking the row read is bookkeeping, not a precondition for
    // the message screen; awaiting it put the whole database queue in front of
    // the tap, so opening an SMS waited behind whatever write was running.
    final int id = (row['id']! as num).toInt();
    unawaited(() async {
      try {
        await widget.state.store.markRead(id);
        await widget.state.refreshCounts();
        await widget.state.dismissConversationNotification('${row['sender'] ?? ''}');
      } catch (_) {
        // Bookkeeping only: the message screen is already opening.
      }
    }());
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MessageDetailScreen(
          state: widget.state,
          message: row,
        ),
      ),
    );
    await _load(silent: true);
    await widget.state.refreshCounts();
  }

  /// Ask the platform for the display names of the senders just drawn.
  ///
  /// Once per load, not per row or per rebuild: a contact lookup is a platform
  /// query per address, and the answer cannot change while the row is on screen.
  /// Failures are swallowed inside `resolveContactNames`, so a device without a
  /// contacts provider simply keeps showing the raw addresses it already had.
  void _resolveNames(List<Map<String, Object?>> rows) {
    final List<String> senders = <String>[
      for (final Map<String, Object?> row in rows)
        if (((row['sender'] as String?) ?? '').isNotEmpty) row['sender']! as String,
    ];
    if (senders.isEmpty) return;
    unawaited(widget.state.resolveContactNames(senders));
  }

  /// Open the whole conversation with one sender.
  ///
  /// Deliberately separate from [_open]: the row body still opens the single
  /// message it always did. Only the avatar and the sender name lead here, which
  /// is the affordance Google Messages taught everyone to expect.
  Future<void> _openThread(String address) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SenderThreadScreen(state: widget.state, address: address),
      ),
    );
    if (!mounted) return;
    await _load(silent: true);
    await widget.state.refreshCounts();
  }

  /// The sender sheet: mute, archive, block — with the undo attached.
  ///
  /// Blocking used to live in the message detail as a destructive question with no
  /// undo, and mute and archive had no way in at all. One sheet on the sender name
  /// is where a person looks for "do something about this sender", and every
  /// action it offers is reversible from the snackbar that follows it, so nothing
  /// here is a decision the owner has to be sure about first.
  Future<void> _openSenderSheet(Map<String, Object?> row) async {
    final String address = (row['sender'] as String?) ?? '';
    final int threadId = ((row['thread_id'] as num?) ?? 0).toInt();
    if (address.isEmpty || threadId == 0) return;
    final Map<String, Object?>? info =
        await widget.state.store.threadInfo(threadId);
    if (!mounted) return;
    final bool muted = ((info?['muted'] as num?) ?? row['thread_muted'] ?? 0) == 1;
    final bool archived = ((info?['archived'] as num?) ?? 0) == 1;
    final bool blocked = ((info?['blocked'] as num?) ?? 0) == 1;
    final bool pinned = ((info?['pinned'] as num?) ?? 0) == 1;
    final String displayName = '${info?['display_name'] ?? ''}'.trim();
    final String contactName = widget.state.contactNameFor(address) ?? '';
    final String title = displayName.isNotEmpty
        ? displayName
        : senderThreadTitle(address, contactName: contactName);

    final String? action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext ctx) {
        final Skin sheetSkin = SkinScope.of(ctx);
        return Glass(
          radius: 22,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Typo.title(sheetSkin.text, size: 15)),
                const SizedBox(height: 2),
                Text(address, style: Typo.body(sheetSkin.textFaint, size: 11)),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => Navigator.of(ctx).pop('pin'),
                        icon: Icon(
                          pinned ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                          size: 15,
                        ),
                        label: Text(pinned ? 'Unpin' : 'Pin'),
                        style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 38),
                            textStyle: const TextStyle(fontSize: 11.5)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => Navigator.of(ctx).pop('rename'),
                        icon: const Icon(Icons.edit_outlined, size: 15),
                        label: const Text('Rename'),
                        style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 38),
                            textStyle: const TextStyle(fontSize: 11.5)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => Navigator.of(ctx).pop('call'),
                        icon: const Icon(Icons.call_outlined, size: 15),
                        label: const Text('Call'),
                        style: OutlinedButton.styleFrom(
                            minimumSize: const Size(0, 38),
                            textStyle: const TextStyle(fontSize: 11.5)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _SheetAction(
                  icon: Icons.person_outline_rounded,
                  title: contactName.isEmpty ? 'Add to contacts' : 'View contact',
                  caption: contactName.isEmpty
                      ? 'Save this number in your phonebook.'
                      : 'Open $contactName in your contacts app.',
                  skin: sheetSkin,
                  onTap: () => Navigator.of(ctx).pop('contact'),
                ),
                _SheetAction(
                  icon: muted
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_off_outlined,
                  title: muted ? 'Unmute alerts' : 'Mute alerts',
                  caption: muted
                      ? 'Let this sender alert again.'
                      : 'Stays in the inbox, stops setting off alarms.',
                  skin: sheetSkin,
                  onTap: () => Navigator.of(ctx).pop('mute'),
                ),
                _SheetAction(
                  icon: archived
                      ? Icons.unarchive_outlined
                      : Icons.archive_outlined,
                  title: archived ? 'Unarchive' : 'Archive',
                  caption: archived
                      ? 'Bring this conversation back to the inbox.'
                      : 'Leaves the inbox. Still reachable under Archived.',
                  skin: sheetSkin,
                  onTap: () => Navigator.of(ctx).pop('archive'),
                ),
                _SheetAction(
                  icon: Icons.mark_email_unread_outlined,
                  title: 'Mark unread',
                  caption: 'Show it as unread in the inbox.',
                  skin: sheetSkin,
                  onTap: () => Navigator.of(ctx).pop('unread'),
                ),
                _SheetAction(
                  icon: blocked ? Icons.lock_open_rounded : Icons.block_rounded,
                  title: blocked ? 'Unblock sender' : 'Block',
                  caption: blocked
                      ? 'Restore this sender to the inbox and stop treating them as spam.'
                      : 'Hidden and treated as spam from now on.',
                  skin: sheetSkin,
                  destructive: !blocked,
                  onTap: () => Navigator.of(ctx).pop(blocked ? 'unblock' : 'block'),
                ),
                _SheetAction(
                  icon: Icons.visibility_off_outlined,
                  title: 'Hide conversation',
                  caption: 'Hide every message from this sender in SMSGrid only.',
                  skin: sheetSkin,
                  destructive: true,
                  onTap: () => Navigator.of(ctx).pop('hide'),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (action == null || !mounted) return;

    switch (action) {
      case 'pin':
        await widget.state.store.setThreadPinned(threadId, !pinned);
        if (!mounted) return;
        await _load(silent: true);
        _tell(pinned ? '$title unpinned' : '$title pinned to the top', undo: () async {
          await widget.state.store.setThreadPinned(threadId, pinned);
          if (!mounted) return;
          await _load(silent: true);
        });
      case 'rename':
        final TextEditingController c = TextEditingController(text: displayName);
        final String? next = await showDialog<String>(
          context: context,
          builder: (BuildContext ctx) => AlertDialog(
            title: const Text('Rename conversation'),
            content: TextField(
              controller: c,
              autofocus: true,
              maxLength: 40,
              decoration: InputDecoration(hintText: title),
            ),
            actions: <Widget>[
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, c.text.trim()),
                child: const Text('Save'),
              ),
            ],
          ),
        );
        c.dispose();
        if (next == null || next == displayName) return;
        await widget.state.store.setThreadDisplayName(threadId, next);
        if (!mounted) return;
        await _load(silent: true);
      case 'call':
        final bool ok = await widget.state.bridge.dialNumber(address);
        if (!ok && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not open the dialer')),
          );
        }
      case 'contact':
        final bool ok = contactName.isEmpty
            ? await widget.state.bridge.addContact(address)
            : await widget.state.bridge.viewContact(address);
        if (!ok && contactName.isNotEmpty) {
          await widget.state.bridge.addContact(address);
        } else if (!ok && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not open contacts')),
          );
        }
      case 'mute':
        await widget.state.store.setThreadFlags(threadId, muted: !muted);
        await widget.state.refreshSuppressedSenders();
        if (!mounted) return;
        if (!muted) {
          await widget.state.dismissConversationNotification(address);
        }
        await _load(silent: true);
        _tell(muted
            ? '$title unmuted'
            : '$title muted · its messages stay, without alarms', undo: () async {
          await widget.state.store.setThreadFlags(threadId, muted: muted);
          await widget.state.refreshSuppressedSenders();
          if (!mounted) return;
          await _load(silent: true);
        });
      case 'archive':
        await widget.state.store.setThreadFlags(threadId, archived: !archived);
        if (!mounted) return;
        await _load(silent: true);
        _tell(archived
            ? '$title unarchived'
            : '$title archived · find them under the Archived pill', undo: () async {
          await widget.state.store.setThreadFlags(threadId, archived: archived);
          if (!mounted) return;
          await _load(silent: true);
        });
      case 'unread':
        await widget.state.store.markThreadRead(threadId, read: false);
        await widget.state.refreshCounts();
        if (!mounted) return;
        await _load(silent: true);
        _tell('$title marked unread', undo: () async {
          await widget.state.store.markThreadRead(threadId, read: true);
          await widget.state.refreshCounts();
          if (!mounted) return;
          await _load(silent: true);
        });
      case 'block':
        await widget.state.store.blockThread(threadId);
        await widget.state.refreshSuppressedSenders();
        await widget.state.dismissConversationNotification(address);
        if (!mounted) return;
        await _load(silent: true);
        await widget.state.refreshCounts();
        if (!mounted) return;
        _tell('$title blocked', undo: () async {
          await widget.state.store.unblockThread(threadId);
          await widget.state.refreshSuppressedSenders();
          if (!mounted) return;
          await _load(silent: true);
          await widget.state.refreshCounts();
        });
      case 'unblock':
        await widget.state.store.unblockThread(threadId);
        await widget.state.refreshSuppressedSenders();
        if (!mounted) return;
        await _load(silent: true);
        await widget.state.refreshCounts();
        _tell('$title unblocked', undo: () async {
          await widget.state.store.blockThread(threadId);
          await widget.state.refreshSuppressedSenders();
          if (!mounted) return;
          await _load(silent: true);
          await widget.state.refreshCounts();
        });
      case 'hide':
        final List<int> ids = await widget.state.store.hideThread(threadId);
        await widget.state.dismissConversationNotification(address);
        await widget.state.refreshCounts();
        if (!mounted) return;
        await _load(silent: true);
        _tell('$title hidden from SMSGrid', undo: () async {
          await widget.state.store.restoreMessages(ids);
          await widget.state.onDataReplaced();
          if (!mounted) return;
          await _load(silent: true);
          await widget.state.refreshCounts();
        });
    }
  }

  /// A snackbar with one button that puts things back.
  ///
  /// Undo is the reason these actions can be offered at all: an archive that
  /// cannot be taken back is a delete with a friendlier word.
  void _tell(String message, {required Future<void> Function() undo}) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 6),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () async {
              await undo();
            },
          ),
        ),
      );
  }

  /// Apply a bulk change and leave selection mode.
  Future<void> _bulk({bool? read, bool? star}) async {
    final List<int> ids = _selected.toList();
    if (ids.isEmpty) return;
    if (read != null) await widget.state.store.markMany(ids, read: read);
    if (star != null) await widget.state.store.starMany(ids, starred: star);
    if (!mounted) return;
    setState(_selected.clear);
    await widget.state.refreshCounts();
    await _load(silent: true);
  }

  Future<void> _bulkDelete() async {
    final List<int> ids = _selected.toList();
    if (ids.isEmpty) return;
    final int n = ids.length;
    final bool ok = await _confirm(
      'Delete $n ${n == 1 ? 'message' : 'messages'}?',
      'They leave the inbox. The device copy is untouched, so this only changes what SMSGrid shows.',
    );
    if (!ok) return;
    await widget.state.store.deleteMany(ids);
    if (!mounted) return;
    setState(_selected.clear);
    await widget.state.refreshCounts();
    await _load(silent: true);
  }

  Future<void> _bulkBlock() async {
    final Set<int> threadIds =
        await widget.state.store.threadIdsOf(_selected);
    if (threadIds.isEmpty) return;
    final int n = threadIds.length;
    final bool ok = await _confirm(
      'Block $n ${n == 1 ? 'sender' : 'senders'}?',
      'They are treated as spam from now on and stop becoming alarms.',
    );
    if (!ok) return;
    for (final int t in threadIds) {
      await widget.state.store.blockThread(t);
    }
    await widget.state.refreshSuppressedSenders();
    if (!mounted) return;
    setState(_selected.clear);
    await _load(silent: true);
  }

  Future<void> _bulkMove() async {
    final List<int> ids = _selected.toList();
    if (ids.isEmpty) return;
    final String? category = await showModalBottomSheet<String>(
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
              Text('Move ${ids.length} ${ids.length == 1 ? 'message' : 'messages'}',
                  style: Typo.title(s.text, size: 15)),
              const SizedBox(height: 4),
              Text('Moves these messages only; future messages keep their own sorting.',
                  style: Typo.body(s.textFaint, size: 11.5)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  for (final String c in kCategoryOrder)
                    FilterPill(
                      label: categoryLabel(c),
                      selected: false,
                      color: s.categoryColor(c),
                      onTap: () => Navigator.of(ctx).pop(c),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
    if (category == null || !mounted) return;
    await widget.state.store.setMessagesCategory(ids, category);
    if (!mounted) return;
    setState(_selected.clear);
    await _load(silent: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Moved to ${categoryLabel(category)}')),
    );
  }

  Future<void> _bulkShare() async {
    final List<Map<String, Object?>> selected = <Map<String, Object?>>[
      for (final Map<String, Object?> r in _rows)
        if (_selected.contains(((r['id'] as num?) ?? 0).toInt())) r,
    ];
    if (selected.isEmpty) return;
    final String text = selected
        .map((Map<String, Object?> r) =>
            '${senderLabel('${r['sender'] ?? ''}')}: ${r['body'] ?? ''}')
        .join('\n\n');
    await widget.state.bridge.shareText(text, subject: 'Messages from SMSGrid');
  }

  Future<void> _markAllRead() async {
    await widget.state.store.markAllRead();
    await widget.state.refreshCounts();
    if (!mounted) return;
    await _load(silent: true);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('All messages marked read')),
    );
  }

  Future<bool> _confirm(String title, String body) async {
    final bool? answer = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
    return answer ?? false;
  }

  /// Header caption: the grouped total with the unread figure beside it, in
  /// short form ("12,576 messages · 4,682 unread"). Replaces the separate
  /// two-tile counter strip; unread still stays visible without spending a
  /// whole band above the list on it.
  String _inboxCaption(AppState state) {
    if (_selecting) return '${_selected.length} selected';
    if (_total == 0) return 'Nothing sorted yet';
    final String base = '${countLabel(_total)} messages';
    if (state.unreadCount <= 0) return base;
    return '$base · ${countLabel(state.unreadCount)} unread';
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final AppState state = widget.state;

    // Android's back gesture (a swipe from either edge) used to leave the app
    // entirely while a selection was open, which loses the selection and the place
    // you were in. While selecting, back means "cancel the selection".
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        if (_selecting) setState(_selected.clear);
      },
      child: PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Inbox',
            caption: _inboxCaption(state),
            actions: _selecting
                ? <Widget>[
                    RoundButton(
                      icon: Icons.close_rounded,
                      tooltip: 'Cancel selection',
                      onPressed: () => setState(_selected.clear),
                    ),
                  ]
                : <Widget>[
                    RoundButton(
                      icon: Icons.checklist_rounded,
                      tooltip: 'Select messages',
                      onPressed: _rows.isEmpty
                          ? null
                          : () => setState(() => _selected.add(
                              ((_rows.first['id'] as num?) ?? 0).toInt())),
                    ),
              RoundButton(
                icon: _searchOpen ? Icons.close_rounded : Icons.search_rounded,
                tooltip: 'Search',
                color: _hasFilters && !_searchOpen ? skin.accent : null,
                onPressed: () => setState(() => _searchOpen = !_searchOpen),
              ),
              PopupMenuButton<String>(
                tooltip: 'More',
                color: skin.surface,
                icon: Icon(Icons.more_vert_rounded, color: skin.textDim, size: 20),
                onSelected: (String value) {
                  if (value == 'mark_all_read') _markAllRead();
                },
                itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                  const PopupMenuItem<String>(
                    value: 'mark_all_read',
                    child: Text('Mark all read'),
                  ),
                ],
              ),
              // The bottom bar owns the plus on phones. On wide screens there
              // is no bar, so the header keeps a compose button for the rail.
              if (MediaQuery.sizeOf(context).width >= 940)
                RoundButton(
                  icon: Icons.edit_rounded,
                  tooltip: 'New message',
                  onPressed: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (BuildContext _) => ComposeScreen(state: state),
                      ),
                    );
                    if (!mounted) return;
                    await state.refreshCounts();
                    await _load();
                  },
                ),
            ],
          ),
          if (_searchOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: _SearchField(
                      controller: _search,
                      onChanged: _onQueryChanged,
                      skin: skin,
                    ),
                  ),
                  const SizedBox(width: 6),
                  RoundButton(
                    icon: Icons.tune_rounded,
                    tooltip: _hasFilters ? 'Filters active' : 'Filters',
                    color: _hasFilters ? skin.accent : null,
                    onPressed: _openFilters,
                  ),
                ],
              ),
            ),
          if (_hasFilters && !_selecting)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 16, 8),
              child: Row(
                children: <Widget>[
                  Icon(Icons.tune_rounded, size: 13, color: skin.accent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      _filterSummary(),
                      style: Typo.body(skin.accent, size: 11),
                    ),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() {
                        _sinceMs = null;
                        _untilMs = null;
                        _minAmount = null;
                        _maxAmount = null;
                      });
                      _load(silent: true);
                    },
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                    ),
                    child: Text('Clear', style: Typo.body(skin.textDim, size: 11)),
                  ),
                ],
              ),
            ),
          if (_codes.isNotEmpty && !_selecting)
            _CodesBanner(
              codes: _codes,
              skin: skin,
              onCodeUsed: (int codeId) async {
                await state.store.markCodeUsed(codeId);
                if (!mounted) return;
                // Re-read rather than editing the local list: the banner is drawn
                // from `activeCodes`, so a copied code must leave it at once.
                await _load(silent: true);
              },
            ),
          if (_selecting)
            _SelectionBar(
              count: _selected.length,
              skin: skin,
              onMarkRead: () => _bulk(read: true),
              onMarkUnread: () => _bulk(read: false),
              onStar: () => _bulk(star: true),
              onDelete: _bulkDelete,
              onBlock: _bulkBlock,
              onMove: _bulkMove,
              onShare: _bulkShare,
              onSelectAll: () => setState(() {
                _selected
                  ..clear()
                  ..addAll(_rows.map((Map<String, Object?> r) =>
                      ((r['id'] as num?) ?? 0).toInt()));
              }),
            )
          else
            _FilterRow(
              selected: _category,
              counts: _counts,
              skin: skin,
              archivedCount: _archivedTotal,
              blockedCount: _blockedTotal,
              unreadCount: state.unreadCount,
              onSelect: (String c) {
                setState(() => _category = c);
                _load();
              },
            ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Glass(
                radius: 14,
                padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
                borderColor: skin.danger.withValues(alpha: 0.4),
                child: Row(
                  children: <Widget>[
                    Icon(Icons.error_outline_rounded, size: 16, color: skin.danger),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Could not read the local database',
                              style: Typo.body(skin.text, size: 12.5,
                                  weight: FontWeight.w600)),
                          const SizedBox(height: 2),
                          Text(
                            _error!,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Typo.body(skin.textFaint, size: 11),
                          ),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _load,
                      child: Text('Retry', style: Typo.body(skin.accent, size: 12)),
                    ),
                  ],
                ),
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _rows.isEmpty
                    ? EmptyState(
                        icon: _query.isEmpty ? Icons.inbox_rounded : Icons.search_off_rounded,
                        title: _error != null
                            ? 'Could not load messages'
                            : (_query.isEmpty ? 'Nothing here yet' : 'No matches'),
                        message: _error != null
                            ? 'The local database could not be read. Retry above; if it keeps failing, the database may need to be rebuilt.'
                            : (_query.isEmpty
                                ? 'Grant SMS access and tap sync, or load the demo inbox from Settings to see how the sorting behaves.'
                                : 'Try a different word, a sender, or an amount like 499.'),
                        action: _query.isEmpty
                            ? FilledButton.tonal(
                                onPressed: () async {
                                  await state.syncInbox(full: true);
                                  await _load();
                                },
                                child: const Text('Sync device inbox'),
                              )
                            : null,
                      )
                    : _MessageList(
                        // The journey ticket and the Jio strip scroll with the
                        // list instead of sitting above it. Pinned cards ate
                        // most of a phone screen before the first message; the
                        // header, counters and filters stay put, everything
                        // else belongs to the scroll the user is already in.
                        leading: _selecting
                            ? null
                            : ((_departed.isNotEmpty ||
                                    _travel.isNotEmpty ||
                                    _bookings.isNotEmpty) ||
                                    (_jio.hasData && widget.state.jioBannerEnabled) ||
                                    (_pinned.isNotEmpty && _query.isEmpty))
                                ? Column(
                                    crossAxisAlignment: CrossAxisAlignment.stretch,
                                    children: <Widget>[
                                      if (_pinned.isNotEmpty && _query.isEmpty)
                                        _PinnedStrip(
                                          threads: _pinned,
                                          skin: skin,
                                          state: state,
                                          onOpen: (int threadId, String address) async {
                                            await _openThread(address);
                                            await _load(silent: true);
                                          },
                                        ),
                                      if (_departed.isNotEmpty)
                                        _JourneyGreetingCard(
                                          journey: _departed.first,
                                          skin: skin,
                                          onDismiss: () => _dismissJourneyGreeting(
                                            ((_departed.first['id'] as num?) ?? 0)
                                                .toInt(),
                                          ),
                                        ),
                                      if (_travel.isNotEmpty || _bookings.isNotEmpty)
                                        _TravelBanner(
                                          travel: _travel,
                                          bookings: _bookings,
                                          state: state,
                                          skin: skin,
                                          onJourneyDeparted: _onJourneyDeparted,
                                        ),
                                      if (_jio.hasData && widget.state.jioBannerEnabled)
                                        _JioDataBanner(summary: _jio, skin: skin),
                                    ],
                                  )
                                : null,
                        selectedIds: _selecting ? _selected : null,
                        onSelect: (int id) => setState(() {
                          if (_selected.contains(id)) {
                            _selected.remove(id);
                          } else {
                            _selected.add(id);
                          }
                        }),
                        rows: _rows,
                        scroll: _scroll,
                        loadingMore: _loadingMore,
                        total: _total,
                        skin: skin,
                        contactNameFor: state.contactNameFor,
                        onOpenThread: _openThread,
                        onSenderSheet: _selecting ? null : _openSenderSheet,
                        onTap: (Map<String, Object?> row) {
                          final int id = ((row['id'] as num?) ?? 0).toInt();
                          if (_selecting) {
                            setState(() {
                              if (_selected.contains(id)) {
                                _selected.remove(id);
                              } else {
                                _selected.add(id);
                              }
                            });
                            return;
                          }
                          _open(row);
                        },
                        onRefresh: () async {
                          await state.syncInbox();
                          await _load();
                        },
                      ),
          ),
        ],
      ),
      ),
    );
  }
}

class _SearchField extends StatelessWidget {
  const _SearchField({required this.controller, required this.onChanged, required this.skin});

  final TextEditingController controller;
  final ValueChanged<String> onChanged;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      autofocus: true,
      onChanged: onChanged,
      style: Typo.body(skin.text, size: 14),
      cursorColor: skin.accent,
      decoration: InputDecoration(
        isDense: true,
        hintText: 'Search text, sender or amount',
        hintStyle: Typo.body(skin.textFaint, size: 13.5),
        prefixIcon: Icon(Icons.search_rounded, size: 18, color: skin.textFaint),
        filled: true,
        fillColor: skin.surface.withValues(alpha: 0.8),
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: skin.line),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: skin.line),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: skin.accent.withValues(alpha: 0.6)),
        ),
      ),
    );
  }
}

class _FilterRow extends StatelessWidget {
  const _FilterRow({
    required this.selected,
    required this.counts,
    required this.skin,
    required this.onSelect,
    this.archivedCount = 0,
    this.blockedCount = 0,
    this.unreadCount = 0,
  });

  final String selected;
  final Map<String, int> counts;
  final Skin skin;
  final ValueChanged<String> onSelect;

  /// How many messages sit in the archive, for the pill's badge.
  final int archivedCount;
  final int blockedCount;
  final int unreadCount;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: Stack(
        children: <Widget>[
          ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(20, 4, 36, 4),
            children: <Widget>[
              FilterPill(
                label: 'All',
                selected: selected == 'all',
                onTap: () => onSelect('all'),
              ),
              Padding(
                padding: const EdgeInsets.only(left: 7),
                child: FilterPill(
                  label: 'Unread',
                  selected: selected == 'unread',
                  count: unreadCount,
                  onTap: () => onSelect('unread'),
                ),
              ),
              for (final String category in kCategoryOrder)
                Padding(
                  padding: const EdgeInsets.only(left: 7),
                  child: FilterPill(
                    label: categoryLabel(category),
                    selected: selected == category,
                    count: counts[category] ?? 0,
                    color: skin.categoryColor(category),
                    onTap: () => onSelect(category),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(left: 7),
                child: FilterPill(
                  label: 'Starred',
                  selected: selected == 'starred',
                  color: skin.warning,
                  onTap: () => onSelect('starred'),
                ),
              ),
              // Archived mail is reachable, not gone. Archiving used to be another
              // one-way queue: a sender disappeared and nothing said where to. The
              // pill carries its count so an empty archive says so plainly.
              Padding(
                padding: const EdgeInsets.only(left: 7),
                child: FilterPill(
                  label: 'Archived',
                  selected: selected == 'archived',
                  count: archivedCount,
                  onTap: () => onSelect('archived'),
                ),
              ),
              if (blockedCount > 0)
                Padding(
                  padding: const EdgeInsets.only(left: 7),
                  child: FilterPill(
                    label: 'Blocked',
                    selected: selected == 'blocked',
                    count: blockedCount,
                    color: skin.danger,
                    onTap: () => onSelect('blocked'),
                  ),
                ),
            ],
          ),
          // Soft edge so a pill leaving the viewport fades out instead of being
          // sliced mid-word at the right edge of the phone.
          Positioned(
            top: 0,
            bottom: 0,
            right: 0,
            width: 24,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.centerLeft,
                    end: Alignment.centerRight,
                    colors: <Color>[
                      skin.bg.withValues(alpha: 0),
                      skin.bg.withValues(alpha: 0.92),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The nearest journey that has not left yet, plus what the banner needs to say.
///
/// [travel] comes from `upcomingTravel`, which keeps a six-hour grace window so
/// a boarding card does not vanish the minute the train leaves. That window is
/// right for the reminder list but wrong for a banner: "departing" on a journey
/// that left five hours ago is a lie. This filters to the future and returns
/// null when there is nothing left to announce. The store sorts by `due_at`, but
/// the helper sorts again so a caller (or a test) can pass any order and still
/// get the nearest journey.
TravelBannerSummary? travelBannerSummary(
  List<Map<String, Object?>> travel,
  int nowMs,
) {
  final List<Map<String, Object?>> future = <Map<String, Object?>>[
    for (final Map<String, Object?> t in travel)
      if (((t['due_at'] as num?)?.toInt() ?? 0) > nowMs) t,
  ];
  if (future.isEmpty) return null;
  future.sort(
    (Map<String, Object?> a, Map<String, Object?> b) =>
        (((a['due_at'] as num?)?.toInt() ?? 0))
            .compareTo(((b['due_at'] as num?)?.toInt() ?? 0)),
  );
  final Map<String, Object?> nearest = future.first;
  final int dueAt = ((nearest['due_at'] as num?)?.toInt() ?? 0);
  return TravelBannerSummary(
    journey: nearest,
    moreCount: future.length - 1,
    countdown: travelCountdown(dueAt, nowMs: nowMs),
    carrier: travelCarrierOf(nearest),
  );
}

/// "today", "tomorrow", "in 3 days" — the unit a traveller plans in.
///
/// Calendar days rather than rounded hours: a 7pm train tomorrow is "tomorrow"
/// even when it is 25 hours away, and a 1am flight is "tomorrow" at 11pm
/// tonight. Both would read as "today" to a naive hour count.
String travelCountdown(int dueMs, {required int nowMs}) {
  final DateTime due = DateTime.fromMillisecondsSinceEpoch(dueMs);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final DateTime dueDay = DateTime(due.year, due.month, due.day);
  final DateTime today = DateTime(now.year, now.month, now.day);
  final int days = dueDay.difference(today).inDays;
  if (days <= 0) return 'today';
  if (days == 1) return 'tomorrow';
  return 'in $days days';
}

/// Whole calendar days from [nowMs] until [dueMs], clamped at zero. A departure
/// later today is 0 (the live timer's job); tomorrow is 1.
int travelDaysLeft(int dueMs, {required int nowMs}) {
  final DateTime due = DateTime.fromMillisecondsSinceEpoch(dueMs);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final DateTime dueDay = DateTime(due.year, due.month, due.day);
  final DateTime today = DateTime(now.year, now.month, now.day);
  final int days = dueDay.difference(today).inDays;
  return days < 0 ? 0 : days;
}

/// HH:MM:SS remaining until [dueMs], rounded up to the next whole second so a
/// timer never shows 00:00:00 while there is still time left.
String travelTimerLabel(int dueMs, {required int nowMs}) {
  final int left = dueMs - nowMs;
  final int secs = left <= 0 ? 0 : (left + 999) ~/ 1000;
  final int h = secs ~/ 3600;
  final int m = (secs % 3600) ~/ 60;
  final int s = secs % 60;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(h)}:${two(m)}:${two(s)}';
}

/// The company running the journey, from the reminder title the extractor built.
///
/// `extractReminder` titles travel as `<carrier> · PNR <pnr>` ("Train · PNR
/// 4512879032"), so the head of the title is the only carrier field stored. A
/// journey with no title would otherwise render a button that just says "Open".
String travelCarrierOf(Map<String, Object?> journey) {
  final String title = '${journey['title'] ?? ''}'.trim();
  if (title.isEmpty) return 'journey';
  final String head = title.split('·').first.trim();
  return head.isEmpty ? 'journey' : head;
}

/// What the travel banner renders, with the day arithmetic already done.
class TravelBannerSummary {
  const TravelBannerSummary({
    required this.journey,
    required this.moreCount,
    required this.countdown,
    required this.carrier,
  });

  /// The soonest journey that has not departed.
  final Map<String, Object?> journey;

  /// Journeys beyond [journey]; the banner shows "+N more" when this is > 0.
  final int moreCount;
  final String countdown;
  final String carrier;
}

/// An upcoming journey, at the top of the inbox.
///
/// Missing a boarding time is the one failure this app can prevent that cannot be
/// undone, so it earns a banner rather than a line in a list further down.
/// Date label for the Jio strip: Today, Yesterday, then "24 Dec".
String _jioDayName(int epochMs, int nowMs) {
  final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
  final DateTime now = DateTime.fromMillisecondsSinceEpoch(nowMs);
  final int delta = DateTime(now.year, now.month, now.day)
      .difference(DateTime(d.year, d.month, d.day))
      .inDays;
  if (delta == 0) return 'Today';
  if (delta == 1) return 'Yesterday';
  return DateFormat('d MMM').format(d);
}

/// Jio's daily data, read from the JioPay SMS thresholds and drawn as a small
/// strip at the top of the inbox.
///
/// The bar is the percentage the latest alert states (50%, 90%, 100%, or any
/// other value Jio sends) and the quota is the plan's own printed daily quota
/// (2.5 GB here; 1.5 GB or 2 GB for another plan). With no alert yet today the
/// bar is empty at the daily reset and the last alert is named underneath.
class _JioDataBanner extends StatelessWidget {
  const _JioDataBanner({required this.summary, required this.skin});

  final JioDataSummary summary;
  final Skin skin;

  static const Color _jioBlue = Color(0xFF5B8CFF);

  Color get _barColor {
    final int p = summary.percent;
    if (summary.today == null) return _jioBlue;
    if (p >= 100) return skin.danger;
    if (p >= 80) return skin.warning;
    return _jioBlue;
  }

  String _detail(int nowMs) {
    final JioDayUsage? today = summary.today;
    if (today == null) {
      final JioDailyAlert last = summary.last!;
      return '${summary.quotaLabel} daily quota · last alert '
          '${_jioDayName(last.receivedAt, nowMs)} (${last.percent}%)';
    }
    return '${gbLabel(summary.usedGb)} used · ${gbLabel(summary.remainingGb)} left '
        'of ${summary.quotaLabel}';
  }

  @override
  Widget build(BuildContext context) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final String detail = _detail(nowMs);
    final Color bar = _barColor;
    final String headline =
        summary.today == null ? 'No alert today' : '${summary.percent}% used';
    final String spoken = 'Jio daily data: $headline. $detail. Tap for history.';
    void open() => _openJioHistory(context, summary, skin);

    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 2, 0, 8),
      child: Glass(
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 13),
        glow: bar,
        child: Semantics(
          button: true,
          label: spoken,
          onTap: open,
          child: ExcludeSemantics(
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: open,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  // Header: icon badge, title, quota pill.
                  Row(
                    children: <Widget>[
                      Container(
                        width: 26,
                        height: 26,
                        decoration: BoxDecoration(
                          color: _jioBlue.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                              color: _jioBlue.withValues(alpha: 0.26)),
                        ),
                        child: const Icon(Icons.signal_cellular_alt_rounded,
                            size: 14, color: _jioBlue),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'JIO DAILY DATA',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.label(skin.textDim, size: 10.5),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 9, vertical: 4),
                        decoration: BoxDecoration(
                          color: _jioBlue.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(
                              color: _jioBlue.withValues(alpha: 0.28)),
                        ),
                        child: Text(
                          '${summary.quotaLabel} / day',
                          style: Typo.body(bar, size: 10.5,
                              weight: FontWeight.w700, height: 1.1),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  // Headline and detail stack instead of competing for one
                  // narrow line; the chevron sits in its own gutter.
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              headline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Typo.num(
                                summary.today == null ? skin.text : bar,
                                size: 20,
                                weight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              detail,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Typo.body(skin.textDim,
                                  size: 11.5, height: 1.35),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Icon(Icons.chevron_right_rounded,
                          size: 18, color: skin.textFaint),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(999),
                    child: LinearProgressIndicator(
                      value: summary.fraction,
                      minHeight: 6,
                      backgroundColor: skin.line,
                      valueColor: AlwaysStoppedAnimation<Color>(bar),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> _openJioHistory(
  BuildContext context,
  JioDataSummary summary,
  Skin skin,
) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (BuildContext ctx) {
      final Skin sk = SkinScope.of(ctx);
      return _JioHistorySheet(summary: summary, skin: sk);
    },
  );
}

class _JioHistorySheet extends StatelessWidget {
  const _JioHistorySheet({required this.summary, required this.skin});

  final JioDataSummary summary;
  final Skin skin;

  Color _colorFor(int percent, {bool today = false}) {
    if (today) {
      if (percent >= 100) return skin.danger;
      if (percent >= 80) return skin.warning;
    }
    return _JioDataBanner._jioBlue;
  }

  @override
  Widget build(BuildContext context) {
    final int nowMs = DateTime.now().millisecondsSinceEpoch;
    final JioDayUsage? today = summary.today;
    final JioDailyAlert? last = summary.last;
    final Color todayColor = _colorFor(summary.percent, today: true);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const Icon(Icons.signal_cellular_alt_rounded,
                      size: 19, color: _JioDataBanner._jioBlue),
                  const SizedBox(width: 8),
                  Text('Jio daily data',
                      style: Typo.title(skin.text, size: 18)),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                'Read from JioPay daily-usage SMS on this phone.',
                style: Typo.body(skin.textFaint, size: 11.5, height: 1.35),
              ),
              const SizedBox(height: 12),
              Glass(
                padding: const EdgeInsets.all(14),
                glow: today == null ? null : todayColor,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: <Widget>[
                        Text(
                          today == null ? 'No alert today' : '${summary.percent}% used',
                          style: Typo.title(
                            today == null ? skin.textDim : todayColor,
                            size: 24,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          '${summary.quotaLabel} quota',
                          style: Typo.body(skin.textDim, size: 11.5),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: LinearProgressIndicator(
                        value: summary.fraction,
                        minHeight: 9,
                        backgroundColor: skin.line,
                        valueColor: AlwaysStoppedAnimation<Color>(
                          today == null ? _JioDataBanner._jioBlue : todayColor,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      today == null
                          ? 'Daily quota resets at midnight and Jio texts at each '
                              'threshold.${last == null ? '' : ' Last alert ${_jioDayName(last.receivedAt, nowMs)}: ${last.percent}%.'}'
                          : '${gbLabel(summary.usedGb)} used · ${gbLabel(summary.remainingGb)} left '
                              'of ${summary.quotaLabel} · updated ${clockTime(today.latest.receivedAt)}',
                      style: Typo.body(skin.textDim, size: 11.5, height: 1.4),
                    ),
                    if (today != null && summary.percent >= 100) ...<Widget>[
                      const SizedBox(height: 4),
                      Text(
                        'Daily quota exhausted · speed reduced to 64 Kbps',
                        style: Typo.body(skin.danger, size: 11.5,
                            weight: FontWeight.w600),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Text('Recent days', style: Typo.label(skin.textFaint)),
              const SizedBox(height: 6),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: summary.days.length > 14 ? 14 : summary.days.length,
                  separatorBuilder: (BuildContext _, int _) =>
                      Divider(height: 1, color: skin.lineSoft),
                  itemBuilder: (BuildContext _, int i) {
                    final JioDayUsage d = summary.days[i];
                    final Color c = _colorFor(d.latest.percent, today: true);
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Row(
                        children: <Widget>[
                          SizedBox(
                            width: 78,
                            child: Text(
                              _jioDayName(d.dayStartMs, nowMs),
                              style: Typo.body(skin.text, size: 12.5,
                                  weight: FontWeight.w600),
                            ),
                          ),
                          Expanded(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(3),
                              child: LinearProgressIndicator(
                                value: d.fraction,
                                minHeight: 5,
                                backgroundColor: skin.line,
                                valueColor: AlwaysStoppedAnimation<Color>(c),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          SizedBox(
                            width: 46,
                            child: Text(
                              '${d.latest.percent}%',
                              textAlign: TextAlign.right,
                              style: Typo.num(c, size: 12.5,
                                  weight: FontWeight.w700),
                            ),
                          ),
                          const SizedBox(width: 8),
                          SizedBox(
                            width: 86,
                            child: Text(
                              '${gbLabel(d.latest.usedGb)} / ${gbLabel(d.latest.quotaGb)}',
                              textAlign: TextAlign.right,
                              style: Typo.body(skin.textFaint, size: 10.5),
                            ),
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

/// Upcoming journeys and app bookings (BookMyShow, RedBus, District, TicketNew,
/// IRCTC UTS) at the top of the inbox.
///
/// The old banner showed only the nearest journey and put "+N more" in its
/// subtitle with no way to reach those N. Now the nearest journey keeps its
/// Compact row of pinned conversations above the inbox banners. Pinning a
/// sender keeps them one tap away without changing the newest-first message list.
class _PinnedStrip extends StatelessWidget {
  const _PinnedStrip({
    required this.threads,
    required this.skin,
    required this.state,
    required this.onOpen,
  });

  final List<Map<String, Object?>> threads;
  final Skin skin;
  final AppState state;
  final void Function(int threadId, String address) onOpen;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: SizedBox(
        height: 42,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: threads.length,
          separatorBuilder: (_, _) => const SizedBox(width: 7),
          itemBuilder: (BuildContext context, int i) {
            final Map<String, Object?> t = threads[i];
            final String address = '${t['address'] ?? ''}';
            final String custom = '${t['display_name'] ?? ''}'.trim();
            final String contact = state.contactNameFor(address) ?? '';
            final String name = custom.isNotEmpty
                ? custom
                : contact.isNotEmpty
                    ? contact
                    : senderLabel(address);
            final int unread = ((t['unread'] as num?) ?? 0).toInt();
            return Material(
              color: Colors.transparent,
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                onTap: () => onOpen(((t['id'] as num?) ?? 0).toInt(), address),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 11),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(12),
                    color: skin.surface.withValues(alpha: 0.82),
                    border: Border.all(
                      color: unread > 0
                          ? skin.accent.withValues(alpha: 0.45)
                          : skin.line,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(Icons.push_pin_rounded, size: 12, color: skin.accent),
                      const SizedBox(width: 5),
                      Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(skin.text, size: 12,
                            weight: unread > 0 ? FontWeight.w700 : FontWeight.w500),
                      ),
                      if (unread > 0) ...<Widget>[
                        const SizedBox(width: 5),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(7),
                            color: skin.accent.withValues(alpha: 0.18),
                          ),
                          child: Text('$unread',
                              style: Typo.num(skin.accent, size: 9.5,
                                  weight: FontWeight.w700)),
                        ),
                      ],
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

/// one-tap View SMS, and whenever there is anything beyond it — a second trip, or
/// any booking card — an explicit "View all N trips & bookings" row opens a
/// board listing every one of them with its own View SMS / Open link.
/// The line under the post-journey greeting: train name (or operator) and the
/// route as readable station names, from the reminder the extractor stored.
String journeyGreetingLine(Map<String, Object?> row) {
  final List<String> bits = <String>[];
  final String trainName = '${row['train_name'] ?? ''}'.trim();
  if (trainName.isNotEmpty) {
    bits.add(trainName);
  } else {
    final String carrier = travelCarrierOf(row);
    if (carrier.isNotEmpty && carrier.toLowerCase() != 'journey') {
      bits.add(carrier);
    }
  }
  final String from = '${row['from_code'] ?? ''}'.trim();
  final String to = '${row['to_code'] ?? ''}'.trim();
  if (from.isNotEmpty && to.isNotEmpty) {
    bits.add('${railStationName(from)} → ${railStationName(to)}');
  } else if (from.isNotEmpty) {
    bits.add('From ${railStationName(from)}');
  } else if (to.isNotEmpty) {
    bits.add('To ${railStationName(to)}');
  }
  if (bits.isEmpty) {
    final String title = '${row['title'] ?? ''}'.trim();
    if (title.isNotEmpty) bits.add(title);
  }
  return bits.join(' · ');
}

/// Shown in the inbox after a journey's departure time has passed: a warm
/// welcome-back card instead of silently dropping the ticket the moment the
/// countdown reaches zero. Dismissible; remembered for the day in settings.
///
/// The entry is staged like the moment it marks: the card fades in, a tick mark
/// draws itself on the card, and only then does the greeting slide up — so a
/// timer that reaches zero visibly "completes" rather than just swapping text.
class _JourneyGreetingCard extends StatefulWidget {
  const _JourneyGreetingCard({
    required this.journey,
    required this.skin,
    required this.onDismiss,
  });

  final Map<String, Object?> journey;
  final Skin skin;
  final VoidCallback onDismiss;

  @override
  State<_JourneyGreetingCard> createState() => _JourneyGreetingCardState();
}

class _JourneyGreetingCardState extends State<_JourneyGreetingCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 650),
  )..forward();
  bool _motionChecked = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_motionChecked) return;
    _motionChecked = true;
    if (MediaQuery.maybeOf(context)?.disableAnimations ?? false) {
      _controller.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant _JourneyGreetingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.journey['id'] != widget.journey['id']) {
      _controller.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = widget.skin;
    final String line = journeyGreetingLine(widget.journey);
    final Animation<double> cardFade = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.0, 0.18, curve: Curves.easeOut),
    );
    final Animation<double> textIn = CurvedAnimation(
      parent: _controller,
      curve: const Interval(0.52, 0.96, curve: Curves.easeOutCubic),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 8),
      child: Semantics(
        container: true,
        label: line.isEmpty
            ? 'Journey complete. Hope you had a pleasant journey!'
            : 'Journey complete. Hope you had a pleasant journey! $line',
        child: FadeTransition(
          opacity: cardFade,
          child: Glass(
            radius: 16,
            padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
            borderColor: skin.positive.withValues(alpha: 0.30),
            child: Row(
              children: <Widget>[
                AnimatedBuilder(
                  animation: _controller,
                  builder: (BuildContext context, Widget? child) {
                    final double tick = const Interval(
                      0.04,
                      0.52,
                      curve: Curves.easeOutCubic,
                    ).transform(_controller.value);
                    return SizedBox(
                      width: 38,
                      height: 38,
                      child: CustomPaint(
                        painter: _GreetingTickPainter(
                          progress: tick,
                          color: skin.positive,
                        ),
                      ),
                    );
                  },
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: AnimatedBuilder(
                    animation: _controller,
                    builder: (BuildContext context, Widget? child) {
                      final double t = textIn.value;
                      return Opacity(
                        opacity: t.clamp(0.0, 1.0),
                        child: Transform.translate(
                          offset: Offset(0, (1 - t) * 10),
                          child: child,
                        ),
                      );
                    },
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          'Hope you had a pleasant journey!',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.body(
                            skin.text,
                            size: 14,
                            weight: FontWeight.w700,
                            height: 1.25,
                          ),
                        ),
                        if (line.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 3),
                          Text(
                            line,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Typo.body(
                              skin.textDim,
                              size: 11.5,
                              height: 1.3,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Dismiss',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onDismiss,
                  icon: Icon(
                    Icons.close_rounded,
                    size: 17,
                    color: skin.textFaint,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Paints the tick mark drawing itself in the greeting card's badge: the tinted
/// circle pops in first, then the two strokes of the tick sweep from left to
/// right with rounded caps.
class _GreetingTickPainter extends CustomPainter {
  const _GreetingTickPainter({required this.progress, required this.color});

  final double progress;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0) return;
    final Offset center = size.center(Offset.zero);
    final double radius = size.shortestSide / 2;
    final double circleT = (progress / 0.34).clamp(0.0, 1.0);
    final double scale = circleT == 0
        ? 0
        : (0.85 + 0.15 * Curves.easeOutBack.transform(circleT))
            .clamp(0.0, 1.08);
    canvas.save();
    canvas.translate(center.dx, center.dy);
    canvas.scale(scale);
    canvas.translate(-center.dx, -center.dy);
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = color.withValues(alpha: 0.14),
    );
    canvas.drawCircle(
      center,
      radius - 0.8,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = color.withValues(alpha: 0.36),
    );
    canvas.restore();

    final double tickT = ((progress - 0.18) / 0.82).clamp(0.0, 1.0);
    if (tickT <= 0) return;
    final Paint pen = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final Offset p1 = Offset(size.width * 0.28, size.height * 0.52);
    final Offset p2 = Offset(size.width * 0.43, size.height * 0.67);
    final Offset p3 = Offset(size.width * 0.73, size.height * 0.34);
    final double first = (tickT * 2).clamp(0.0, 1.0);
    final double second = (tickT * 2 - 1).clamp(0.0, 1.0);
    canvas.drawLine(p1, Offset.lerp(p1, p2, first)!, pen);
    if (second > 0) {
      canvas.drawLine(p2, Offset.lerp(p2, p3, second)!, pen);
    }
  }

  @override
  bool shouldRepaint(covariant _GreetingTickPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

class _TravelBanner extends StatelessWidget {
  const _TravelBanner({
    required this.travel,
    required this.bookings,
    required this.state,
    required this.skin,
    this.onJourneyDeparted,
  });

  final List<Map<String, Object?>> travel;
  final List<Map<String, Object?>> bookings;
  final AppState state;
  final Skin skin;

  /// Fired when the departure countdown reaches zero while the banner is open.
  final VoidCallback? onJourneyDeparted;

  List<Map<String, Object?>> _futureTrips(int nowMs) {
    final List<Map<String, Object?>> future = <Map<String, Object?>>[
      for (final Map<String, Object?> t in travel)
        if (((t['due_at'] as num?)?.toInt() ?? 0) > nowMs) t,
    ];
    future.sort(
      (Map<String, Object?> a, Map<String, Object?> b) =>
          (((a['due_at'] as num?)?.toInt() ?? 0))
              .compareTo(((b['due_at'] as num?)?.toInt() ?? 0)),
    );
    return future;
  }

  Future<void> _openMessage(BuildContext context, Map<String, Object?> fields) async {
    final int? id = ((fields['id'] ?? fields['message_id_ref']) as num?)?.toInt();
    if (id == null || !context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MessageDetailScreen(
          state: state,
          message: <String, Object?>{
            'id': id,
            'sender': fields['sender'] ?? '',
            'body': fields['body'] ?? '',
            'received_at': fields['received_at'] ?? 0,
            'category': 'order',
            'starred': 0,
            'read': 1,
          },
        ),
      ),
    );
  }

  Future<void> _openLink(BuildContext context, String url) async {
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

  Future<void> _openBoard(BuildContext context, List<Map<String, Object?>> trips) async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext sheetCtx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 12),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(sheetCtx).size.height * 0.82,
              ),
              child: Glass(
                radius: 24,
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Icon(Icons.confirmation_number_outlined, size: 18, color: skin.warning),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Trips & bookings',
                            style: Typo.body(skin.text, size: 15, weight: FontWeight.w600),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          tooltip: 'Close',
                          onPressed: () => Navigator.of(sheetCtx).pop(),
                          icon: Icon(Icons.close_rounded, size: 20, color: skin.textDim),
                        ),
                      ],
                    ),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        padding: const EdgeInsets.only(top: 4, bottom: 6),
                        children: <Widget>[
                          if (trips.isNotEmpty) ...<Widget>[
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6, top: 2),
                              child: Text('UPCOMING TRIPS',
                                  style: Typo.label(skin.textFaint, size: 10.5)),
                            ),
                            for (final Map<String, Object?> t in trips)
                              _boardTripRow(context, sheetCtx, t, now),
                          ],
                          if (bookings.isNotEmpty) ...<Widget>[
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6, top: 10),
                              child: Text('BOOKINGS',
                                  style: Typo.label(skin.textFaint, size: 10.5)),
                            ),
                            for (final Map<String, Object?> row in bookings)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: BookingCard(
                                  row: row,
                                  skin: skin,
                                  onViewSms: () {
                                    Navigator.of(sheetCtx).pop();
                                    _openMessage(context, row);
                                  },
                                  onOpen: () => _openLink(sheetCtx, '${row['url'] ?? ''}'),
                                ),
                              ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _boardTripRow(
    BuildContext context,
    BuildContext sheetCtx,
    Map<String, Object?> t,
    int now,
  ) {
    final int dueAt = ((t['due_at'] as num?) ?? 0).toInt();
    final String title = '${t['title'] ?? 'Upcoming journey'}';
    final List<String> details = travelDetailBits(t);
    final Color color = bookingColor(skin, title, 'train');
    final String when = '${travelCountdown(dueAt, nowMs: now)} · ${istTimeLabel(dueAt)}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Glass(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: <Widget>[
            Icon(Icons.train_rounded, size: 18, color: color),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Typo.body(skin.text, size: 12.5, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    when,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Typo.body(color, size: 10.5),
                  ),
                  if (details.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      details.join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.textDim, size: 10, height: 1.3),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            InkWell(
              borderRadius: BorderRadius.circular(8),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _openMessage(context, t);
              },
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: color.withValues(alpha: 0.32)),
                ),
                child: Text(
                  'View SMS',
                  style: Typo.body(color, size: 10, weight: FontWeight.w600, height: 1.2),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pill(Color color, {String label = 'View SMS'}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: skin.dark ? 0.16 : 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.36)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            label,
            style: Typo.body(color, size: 11, weight: FontWeight.w700, height: 1.15),
          ),
          const SizedBox(width: 3),
          Icon(Icons.chevron_right_rounded, size: 14, color: color),
        ],
      ),
    );
  }

  static String _field(Map<String, Object?> row, String key) =>
      '${row[key] ?? ''}'.trim();

  /// Every ticket detail as a labelled fact tile, in the order a traveller
  /// reads them. The old banner glued these into one dot-separated paragraph
  /// that wrapped across three lines; separate tiles keep each value findable.
  List<_TicketFact> _facts(Map<String, Object?> t) {
    final List<_TicketFact> out = <_TicketFact>[];
    final String status = _field(t, 'ticket_status');
    if (status.isNotEmpty) out.add(_TicketFact('STATUS', status));
    final String cls = _field(t, 'travel_class');
    if (cls.isNotEmpty) out.add(_TicketFact('CLASS', cls));
    final String coach = _field(t, 'coach');
    if (coach.isNotEmpty) out.add(_TicketFact('COACH', coach));
    final String seat = _field(t, 'seat');
    if (seat.isNotEmpty) out.add(_TicketFact('SEAT', seat));
    final String berth = _field(t, 'berth');
    if (berth.isNotEmpty) out.add(_TicketFact('BERTH', berth));
    final String boarding = _field(t, 'boarding_point');
    if (boarding.isNotEmpty) {
      out.add(_TicketFact('BOARDING', railStationName(boarding)));
    }
    final String trainNo = _field(t, 'vehicle_no');
    if (trainNo.isNotEmpty) out.add(_TicketFact('TRAIN', trainNo));
    final String chart = _field(t, 'chart_status');
    if (chart.isNotEmpty) {
      out.add(_TicketFact('CHART', chart.replaceFirst(RegExp(r'^Chart\s+'), '')));
    }
    return out;
  }

  String _shortDate(int epochMs) {
    final DateTime d =
        DateTime.fromMillisecondsSinceEpoch(epochMs + kIstOffset, isUtc: true);
    return '${d.day} ${DateFormat('MMM').format(d)}';
  }

  /// `Thanjavur → Chennai Egmore` in display type, with the train name (when
  /// the SMS gave one) tucked underneath instead of inside a facts paragraph.
  Widget _routeLine(Map<String, Object?> t) {
    final String from = _field(t, 'from_code');
    final String to = _field(t, 'to_code');
    final String trainName = _field(t, 'train_name');
    final bool hasRoute = from.isNotEmpty && to.isNotEmpty;
    if (!hasRoute) {
      if (trainName.isEmpty) return const SizedBox.shrink();
      return Text(
        trainName,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: Typo.title(skin.text, size: 15, weight: FontWeight.w700),
      );
    }
    final TextStyle place = Typo.title(skin.text, size: 16, weight: FontWeight.w700);
    final TextStyle arrow = Typo.title(skin.warning, size: 16, weight: FontWeight.w700);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Text.rich(
          TextSpan(children: <InlineSpan>[
            TextSpan(text: railStationName(from), style: place),
            TextSpan(text: ' → ', style: arrow),
            TextSpan(text: railStationName(to), style: place),
          ]),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (trainName.isNotEmpty) ...<Widget>[
          const SizedBox(height: 3),
          Text(
            trainName,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Typo.body(skin.textDim, size: 11, height: 1.2),
          ),
        ],
      ],
    );
  }

  /// The ticket-stub grid: labelled tiles on the left and the time-left tile
  /// filling the right column. A phone shows two fact tiles per row (one when
  /// there are only a couple of facts) and a wide desktop rail shows three.
  ///
  /// The old grid calculated tile widths from the padded panel's outer width
  /// and wrapped inside the padded width, so the third column overflowed by a
  /// hair and wrapped to two columns — leaving the right third of every row
  /// empty. Measuring inside the padding and subtracting a hair keeps the
  /// columns exact; the reserved right tile is the countdown.
  Widget _factsPanel(
    List<_TicketFact> facts, {
    required int dueAt,
    VoidCallback? onFinished,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(11, 10, 11, 10),
      decoration: BoxDecoration(
        color: skin.warning.withValues(alpha: skin.dark ? 0.07 : 0.08),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: skin.warning.withValues(alpha: 0.18)),
      ),
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints c) {
          const double gap = 8;
          final double inner = c.maxWidth;
          final bool wide = inner >= 500;
          final double countdownW = wide ? 128 : 96;
          final double factsW = inner > countdownW + gap ? inner - countdownW - gap : 0;
          final int cols = wide ? 3 : (facts.length <= 2 ? 1 : 2);
          final double raw =
              cols > 0 ? (factsW - gap * (cols - 1)) / cols : 0;
          final double tileWidth = raw > 0.02 ? raw - 0.01 : 0;
          return IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(
                  child: Wrap(
                    spacing: gap,
                    runSpacing: 9,
                    children: <Widget>[
                      for (final _TicketFact f in facts)
                        SizedBox(
                          width: tileWidth,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                f.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Typo.label(skin.textFaint, size: 8.5),
                              ),
                              const SizedBox(height: 2),
                              FittedBox(
                                fit: BoxFit.scaleDown,
                                alignment: Alignment.centerLeft,
                                child: Text(
                                  f.value,
                                  maxLines: 1,
                                  style: Typo.num(skin.text,
                                      size: 14, weight: FontWeight.w700),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: gap),
                SizedBox(
                  width: countdownW,
                  child: TravelRemainingTile(
                    dueMs: dueAt,
                    skin: skin,
                    onFinished: onFinished,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> trips = _futureTrips(now);
    if (trips.isEmpty && bookings.isEmpty) return const SizedBox.shrink();
    final int total = trips.length + bookings.length;
    final bool hasTrip = trips.isNotEmpty;
    final bool showAllRow = total > 1;
    final Color accent = hasTrip ? skin.warning : const Color(0xFFF472B6);

    Widget body;
    if (hasTrip) {
      final Map<String, Object?> t = trips.first;
      final int dueAt = ((t['due_at'] as num?) ?? 0).toInt();
      final String title = '${t['title'] ?? 'Upcoming journey'}';
      final List<_TicketFact> facts = _facts(t);
      final String? tripPnr = pnrOfRow(t);
      final String countdown = travelCountdown(dueAt, nowMs: now);
      final String spoken = <String>[
        'Upcoming journey',
        title,
        '$countdown ${istTimeLabel(dueAt)}',
        for (final _TicketFact f in facts) '${f.label.toLowerCase()} ${f.value}',
        'View message',
      ].join('. ');

      // The card opens the booking SMS, not an external site. Tapping a banner
      // used to jump straight to the IRCTC enquiry page, which hid the message
      // the reminder came from and gave no chance to copy the PNR first.
      body = Semantics(
        button: true,
        label: spoken,
        onTap: () => _openMessage(context, t),
        child: ExcludeSemantics(
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: () => _openMessage(context, t),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // Header: transport badge, title and the View SMS action.
                Row(
                  children: <Widget>[
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: skin.warning.withValues(alpha: skin.dark ? 0.15 : 0.12),
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(color: skin.warning.withValues(alpha: 0.30)),
                      ),
                      child: Icon(Icons.train_rounded, size: 18, color: skin.warning),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Typo.body(skin.text,
                                size: 13.5, weight: FontWeight.w700, height: 1.2),
                          ),
                          const SizedBox(height: 2),
                          Text('UPCOMING JOURNEY',
                              style: Typo.label(skin.textFaint, size: 8.5)),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    _pill(skin.warning),
                  ],
                ),
                const SizedBox(height: 12),
                // Itinerary: departure time in its own column, route beside it.
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    SizedBox(
                      width: 86,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              istTimeLabel(dueAt),
                              maxLines: 1,
                              style: Typo.num(skin.text,
                                  size: 24, weight: FontWeight.w700, tracking: -0.8),
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            countdown.toUpperCase(),
                            style: Typo.label(skin.warning, size: 9.5, weight: FontWeight.w700),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _shortDate(dueAt),
                            style: Typo.body(skin.textFaint, size: 10.5, height: 1.15),
                          ),
                        ],
                      ),
                    ),
                    Container(width: 1, height: 50, color: skin.line),
                    const SizedBox(width: 12),
                    Expanded(child: _routeLine(t)),
                  ],
                ),
                if (facts.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 12),
                  _factsPanel(
                    facts,
                    dueAt: dueAt,
                    onFinished: onJourneyDeparted,
                  ),
                ],
                if (tripPnr != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Row(
                    children: <Widget>[
                      OutlinedButton.icon(
                        onPressed: () => requestPnrStatus(context, state, t),
                        icon: Icon(Icons.sync_rounded, size: 14, color: skin.warning),
                        label: Text(
                          'PNR Status',
                          style: Typo.body(skin.warning, size: 11,
                              weight: FontWeight.w700),
                        ),
                        style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 34),
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          side: BorderSide(
                            color: skin.warning.withValues(alpha: 0.55),
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(17),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            if (currentStatusText(t) != null)
                              Text(
                                '${currentStatusText(t)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Typo.body(skin.textDim, size: 10,
                                        height: 1.25)
                                    .copyWith(fontStyle: FontStyle.italic),
                              ),
                            if ((t['pnr_checked_at'] as num?) != null)
                              Text(
                                pnrCheckedLabel(
                                    (t['pnr_checked_at'] as num).toInt()),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Typo.body(skin.textFaint, size: 10,
                                        height: 1.25)
                                    .copyWith(fontStyle: FontStyle.italic),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    } else {
      final Map<String, Object?> latest = bookings.first;
      final String brand = '${latest['brand'] ?? 'Booking'}';
      final String category = '${latest['category'] ?? 'other'}';
      final String headline = total == 1 ? bookingTitle(latest) : 'Bookings';
      final String line = total == 1
          ? _bookingLine(latest)
          : '$total saved · BookMyShow, RedBus, District and more';
      body = Semantics(
        button: true,
        label: 'Bookings: $total saved. View all.',
        onTap: () => _openBoard(context, trips),
        child: ExcludeSemantics(
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: () => _openBoard(context, trips),
            child: Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: skin.dark ? 0.15 : 0.12),
                    borderRadius: BorderRadius.circular(11),
                    border: Border.all(color: accent.withValues(alpha: 0.30)),
                  ),
                  child: Icon(bookingIcon(brand, category), size: 17, color: accent),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        headline,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(skin.text,
                            size: 13.5, weight: FontWeight.w700, height: 1.2),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        line,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.body(skin.textDim, size: 11.5, height: 1.3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                _pill(accent, label: 'View all'),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 8),
      child: Glass(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        glow: accent,
        borderColor: hasTrip ? skin.warning.withValues(alpha: 0.24) : null,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            body,
            if (showAllRow) ...<Widget>[
              const SizedBox(height: 10),
              Semantics(
                button: true,
                label: 'View all $total trips and bookings',
                onTap: () => _openBoard(context, trips),
                child: ExcludeSemantics(
                  child: InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => _openBoard(context, trips),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: accent.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Row(
                        children: <Widget>[
                          Icon(Icons.confirmation_number_outlined, size: 14, color: accent),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'View all $total trips & bookings',
                              style: Typo.body(accent,
                                  size: 11.5, weight: FontWeight.w600, height: 1.2),
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, size: 16, color: accent),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _bookingLine(Map<String, Object?> row) {
    final String detail = '${row['detail'] ?? ''}'.trim();
    if (detail.isNotEmpty) return detail;
    final String ref = '${row['ref'] ?? ''}'.trim();
    if (ref.isNotEmpty) return 'Ref $ref';
    final int received = ((row['received_at'] as num?) ?? 0).toInt();
    return received > 0 ? 'Confirmed ${istDateLabel(received)}' : 'Saved from SMS';
  }
}

/// One labelled fact on the itinerary card (label above, value below).
class _TicketFact {
  const _TicketFact(this.label, this.value);

  final String label;
  final String value;
}

/// The time-left tile in the travel facts panel. Days remaining when the
/// journey is on a later calendar day; once departure day arrives it switches
/// to a live HH:MM:SS countdown to the departure time, recalculated from the
/// wall clock every second so it stays honest after a pause or resume.
class TravelRemainingTile extends StatefulWidget {
  const TravelRemainingTile({
    super.key,
    required this.dueMs,
    required this.skin,
    this.clock,
    this.onFinished,
  });

  final int dueMs;
  final Skin skin;

  /// Test seam; production reads the wall clock.
  final int Function()? clock;

  /// Called once when the live countdown reaches the departure time.
  final VoidCallback? onFinished;

  @override
  State<TravelRemainingTile> createState() => _TravelRemainingTileState();
}

class _TravelRemainingTileState extends State<TravelRemainingTile> {
  Timer? _ticker;
  bool _finishedNotified = false;

  int _now() =>
      (widget.clock ?? () => DateTime.now().millisecondsSinceEpoch)();

  void _syncTicker() {
    _ticker?.cancel();
    _ticker = null;
    final int now = _now();
    if (travelDaysLeft(widget.dueMs, nowMs: now) == 0 &&
        widget.dueMs > now) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (Timer timer) {
        if (!mounted) return;
        setState(() {});
        if (widget.dueMs <= _now()) {
          timer.cancel();
          _ticker = null;
          if (!_finishedNotified) {
            _finishedNotified = true;
            widget.onFinished?.call();
          }
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant TravelRemainingTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dueMs != widget.dueMs) {
      _finishedNotified = false;
      _syncTicker();
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = widget.skin;
    final int now = _now();
    final int days = travelDaysLeft(widget.dueMs, nowMs: now);
    final bool today = days == 0;
    final String value = today
        ? travelTimerLabel(widget.dueMs, nowMs: now)
        : '$days';
    final String top = today ? 'DEPARTS IN' : 'TIME LEFT';
    final String bottom = today
        ? 'LIVE'
        : (days == 1 ? 'DAY LEFT' : 'DAYS LEFT');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      decoration: BoxDecoration(
        color: skin.warning.withValues(alpha: skin.dark ? 0.13 : 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: skin.warning.withValues(alpha: 0.30)),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              top,
              maxLines: 1,
              style: Typo.label(skin.warning, size: 8.5),
            ),
          ),
          const SizedBox(height: 3),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              maxLines: 1,
              style: Typo.num(skin.warning,
                  size: today ? 17 : 26, weight: FontWeight.w700),
            ),
          ),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              bottom,
              maxLines: 1,
              style: Typo.label(skin.textFaint, size: 8.5),
            ),
          ),
        ],
      ),
    );
  }
}

/// Live one-time codes, at the top of the inbox where they are needed.
///
/// A code has a life of minutes and belongs where the user already is. Giving it
/// a tab of its own meant noticing the tab, then going there.
class _CodesBanner extends StatelessWidget {
  const _CodesBanner({
    required this.codes,
    required this.skin,
    required this.onCodeUsed,
  });

  final List<Map<String, Object?>> codes;
  final Skin skin;

  /// Marks a code used once it is copied, so the banner stops counting it.
  final Future<void> Function(int codeId) onCodeUsed;

  @override
  Widget build(BuildContext context) {
    final int now = DateTime.now().millisecondsSinceEpoch;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
      child: Glass(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        glow: skin.accent2,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.password_rounded, size: 14, color: skin.accent2),
                const SizedBox(width: 6),
                Text('LIVE ${codes.length == 1 ? 'CODE' : 'CODES'}',
                    style: Typo.label(skin.textFaint)),
              ],
            ),
            const SizedBox(height: 7),
            for (final Map<String, Object?> c in codes.take(3))
              _CodeRow(code: c, skin: skin, now: now, onCopied: onCodeUsed),
          ],
        ),
      ),
    );
  }
}

class _CodeRow extends StatelessWidget {
  const _CodeRow({
    required this.code,
    required this.skin,
    required this.now,
    this.onCopied,
  });

  final Map<String, Object?> code;
  final Skin skin;
  final int now;

  /// Called once the code is on the clipboard, so the caller can mark it used.
  final Future<void> Function(int codeId)? onCopied;

  @override
  Widget build(BuildContext context) {
    final String value = '${code['code'] ?? ''}';
    final String sender = '${code['sender'] ?? ''}';
    final int expires = ((code['expires_at'] as num?) ?? 0).toInt();
    final int left = ((expires - now) / 60000).ceil().clamp(0, 99);

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: <Widget>[
          // The code in the largest weight on the row: it is the whole point.
          Text(
            value,
            style: Typo.num(skin.text, size: 17, weight: FontWeight.w700),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              left <= 1 ? '$sender · expiring' : '$sender · ${left}m left',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Typo.body(
                left <= 1 ? skin.warning : skin.textFaint,
                size: 10.5,
              ),
            ),
          ),
          _CopyButton(
            value: value,
            skin: skin,
            onCopied: onCopied == null
                ? null
                : () => onCopied!(((code['id'] as num?) ?? 0).toInt()),
          ),
        ],
      ),
    );
  }
}

class _CopyButton extends StatelessWidget {
  const _CopyButton({required this.value, required this.skin, this.onCopied});

  final String value;
  final Skin skin;

  /// Marking the code used is the difference between copying it and *using* it.
  ///
  /// Without this the banner kept the code live after it had been copied: the
  /// countdown kept running, "needs you today" kept counting it, and the one-time
  /// code sat there looking unread after it had been put on the clipboard. The
  /// only caller of `markCodeUsed` was the legacy codes screen, which nothing but
  /// the screenshot harness reached.
  final Future<void> Function()? onCopied;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      // "Copy" on its own, four times down a banner, says nothing about which
      // code you are about to put on the clipboard.
      button: true,
      label: 'Copy code $value',
      excludeSemantics: true,
      child: TextButton.icon(
        onPressed: () async {
          await Clipboard.setData(ClipboardData(text: value));
          if (onCopied != null) await onCopied!();
          if (!context.mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Copied $value · marked used')),
          );
        },
        icon: const Icon(Icons.copy_rounded, size: 13),
        label: Text('Copy', style: Typo.body(skin.accent, size: 10.5)),
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          minimumSize: const Size(0, 28),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
      ),
    );
  }
}

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.count,
    required this.skin,
    required this.onMarkRead,
    required this.onMarkUnread,
    required this.onStar,
    required this.onDelete,
    required this.onBlock,
    required this.onSelectAll,
    required this.onMove,
    required this.onShare,
  });

  final int count;
  final Skin skin;
  final VoidCallback onMarkRead;
  final VoidCallback onMarkUnread;
  final VoidCallback onStar;
  final VoidCallback onDelete;
  final VoidCallback onBlock;
  final VoidCallback onSelectAll;
  final VoidCallback onMove;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
      child: Glass(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: Row(
          children: <Widget>[
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: <Widget>[
                    _Action(icon: Icons.done_rounded, label: 'Read', skin: skin, onTap: onMarkRead),
                    _Action(
                        icon: Icons.mark_email_unread_outlined,
                        label: 'Unread',
                        skin: skin,
                        onTap: onMarkUnread),
                    _Action(
                        icon: Icons.star_outline_rounded,
                        label: 'Star',
                        skin: skin,
                        onTap: onStar),
                    _Action(
                        icon: Icons.drive_file_move_outline,
                        label: 'Move',
                        skin: skin,
                        onTap: onMove),
                    _Action(
                        icon: Icons.share_outlined,
                        label: 'Share',
                        skin: skin,
                        onTap: onShare),
                    _Action(
                        icon: Icons.block_rounded,
                        label: 'Block',
                        skin: skin,
                        onTap: onBlock),
                    _Action(
                        icon: Icons.delete_outline_rounded,
                        label: 'Delete',
                        skin: skin,
                        danger: true,
                        onTap: onDelete),
                  ],
                ),
              ),
            ),
            TextButton(
              onPressed: onSelectAll,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 36),
              ),
              child: Text('All', style: Typo.body(skin.textDim, size: 11.5)),
            ),
          ],
        ),
      ),
    );
  }
}

class _Action extends StatelessWidget {
  const _Action({
    required this.icon,
    required this.label,
    required this.skin,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final Skin skin;
  final VoidCallback onTap;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final Color colour = danger ? skin.danger : skin.textDim;
    return SizedBox(
      width: 54,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 16, color: colour),
              const SizedBox(height: 2),
              Text(label, style: Typo.body(colour, size: 9.5)),
            ],
          ),
        ),
      ),
    );
  }
}

class _MessageList extends StatelessWidget {
  const _MessageList({
    required this.rows,
    required this.scroll,
    required this.loadingMore,
    required this.total,
    required this.skin,
    required this.onTap,
    required this.onRefresh,
    required this.contactNameFor,
    required this.onOpenThread,
    this.leading,
    this.onSenderSheet,
    this.selectedIds,
    this.onSelect,
  });

  /// A widget shown as the first scrollable item (the Jio data strip).
  final Widget? leading;
  final List<Map<String, Object?>> rows;
  final ScrollController scroll;
  final bool loadingMore;
  final int total;
  final Skin skin;
  final ValueChanged<Map<String, Object?>> onTap;
  final Future<void> Function() onRefresh;

  /// Opens mute/archive/block for a row's sender. Null while selecting.
  final ValueChanged<Map<String, Object?>>? onSenderSheet;

  /// Contact lookup, passed as a function so a row can show a saved name
  /// without every row holding the AppState.
  final String? Function(String) contactNameFor;

  /// Opens the whole conversation with one sender. The row body still opens the
  /// single message; only the avatar and the name call this.
  final ValueChanged<String> onOpenThread;

  /// Null when not selecting; rows then render exactly as before.
  final Set<int>? selectedIds;
  final ValueChanged<int>? onSelect;

  /// Build a flat list of section headers and rows, so the section pinning is
  /// just another item index rather than a nested sliver tree.
  List<_Item> _buckets() {
    final List<_Item> items = <_Item>[];
    int? currentKey;
    for (final Map<String, Object?> row in rows) {
      final int key = _dayKey((row['received_at'] as num?)?.toInt() ?? 0);
      if (key != currentKey) {
        currentKey = key;
        items.add(_Item.header(
          dayLabel((row['received_at'] as num?)?.toInt() ?? 0),
          null,
        ));
      }
      items.add(_Item.row(row));
    }
    return _groupBySender(items);
  }

  /// Collapse runs of messages from one sender.
  ///
  /// The newest row keeps exactly the detail it had; the rest fold behind it. The
  /// grouping itself lives in `sort.dart` as a pure function, so it is unit-tested
  /// rather than only visible by eye.
  static List<_Item> _groupBySender(List<_Item> items) {
    final List<_Item> out = <_Item>[];
    final List<Map<String, Object?>> run = <Map<String, Object?>>[];

    void flush() {
      if (run.isEmpty) return;
      for (final List<Map<String, Object?>> group in sort.groupRunsBySender(run)) {
        out.add(_Item.row(group.first));
        if (group.length > 1) out.add(_Item.group(group.sublist(1)));
      }
      run.clear();
    }

    for (final _Item item in items) {
      if (item.row == null) {
        flush();
        out.add(item);
      } else {
        run.add(item.row!);
      }
    }
    flush();
    return out;
  }

  static int _dayKey(int epochMs) {
    final DateTime d = DateTime.fromMillisecondsSinceEpoch(epochMs);
    return d.year * 10000 + d.month * 100 + d.day;
  }

  @override
  Widget build(BuildContext context) {
    final List<_Item> items = _buckets();
    final bool hasLeading = leading != null;
    return RefreshIndicator(
      color: skin.accent,
      backgroundColor: skin.surface,
      onRefresh: onRefresh,
      child: ListView.builder(
        controller: scroll,
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
        itemCount: items.length + (hasLeading ? 2 : 1),
        itemBuilder: (BuildContext context, int index) {
          if (hasLeading && index == 0) return leading!;
          final int itemIndex = hasLeading ? index - 1 : index;
          if (itemIndex == items.length) {
            return _Footer(loadingMore: loadingMore, shown: rows.length, total: total, skin: skin);
          }
          final _Item item = items[itemIndex];
          if (item.headerTitle != null) {
            return _BucketHeader(
              title: item.headerTitle!,
              caption: item.headerCaption,
              skin: skin,
              first: itemIndex == 0,
            );
          }
          if (item.group != null) {
            return _SenderGroup(
              rows: item.group!,
              skin: skin,
              onTap: onTap,
              contactNameFor: contactNameFor,
              onOpenThread: onOpenThread,
            );
          }
          final Map<String, Object?> row = item.row!;
          final String sender = (row['sender'] as String?) ?? '';
          return Stagger(
            index: itemIndex,
            child: _MessageRow(
              row: row,
              skin: skin,
              contactName: contactNameFor(sender),
              selected: selectedIds
                  ?.contains(((row['id'] as num?) ?? 0).toInt()),
              onTap: () => onTap(row),
              // In selection mode the avatar and the name keep selecting, so a
              // tap that used to toggle a checkbox never opens a whole screen.
              onOpenThread: selectedIds == null
                  ? () => onOpenThread(sender)
                  : null,
              onSenderSheet: selectedIds == null && onSenderSheet != null
                  ? () => onSenderSheet!(row)
                  : null,
              onLongPress: onSelect == null
                  ? null
                  : () => onSelect!(((row['id'] as num?) ?? 0).toInt()),
            ),
          );
        },
      ),
    );
  }
}

class _Item {
  _Item.header(this.headerTitle, this.headerCaption)
      : row = null,
        group = null;
  _Item.row(this.row)
      : headerTitle = null,
        headerCaption = null,
        group = null;

  /// Several messages from one sender, newest first.
  ///
  /// The newest row keeps exactly the detail it had; the rest sit behind a single
  /// line saying how many and from when, so a chatty sender stops eating the list.
  _Item.group(this.group)
      : headerTitle = null,
        headerCaption = null,
        row = null;

  final String? headerTitle;
  final String? headerCaption;
  final Map<String, Object?>? row;
  final List<Map<String, Object?>>? group;
}

/// Older messages from one sender, folded into a single line.
///
/// The newest message keeps its full row above this; the rest are reachable by
/// tapping here, so a sender that sends ten alerts does not own the screen.
class _SenderGroup extends StatefulWidget {
  const _SenderGroup({
    required this.rows,
    required this.skin,
    required this.onTap,
    required this.contactNameFor,
    required this.onOpenThread,
  });

  final List<Map<String, Object?>> rows;
  final Skin skin;
  final ValueChanged<Map<String, Object?>> onTap;
  final String? Function(String) contactNameFor;
  final ValueChanged<String> onOpenThread;

  @override
  State<_SenderGroup> createState() => _SenderGroupState();
}

class _SenderGroupState extends State<_SenderGroup> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final Skin skin = widget.skin;
    final int count = widget.rows.length;
    final int oldest = widget.rows
        .map((Map<String, Object?> r) => (r['received_at'] as num?)?.toInt() ?? 0)
        .reduce((int a, int b) => a < b ? a : b);

    return Padding(
      padding: const EdgeInsets.only(left: 26, bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          InkWell(
            borderRadius: BorderRadius.circular(10),
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
              child: Row(
                children: <Widget>[
                  Icon(
                    _open ? Icons.expand_less_rounded : Icons.expand_more_rounded,
                    size: 15,
                    color: skin.textFaint,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '$count older ${count == 1 ? 'message' : 'messages'} from this sender',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.textFaint, size: 11),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(dayLabel(oldest), style: Typo.body(skin.textFaint, size: 10)),
                ],
              ),
            ),
          ),
          if (_open)
            for (final Map<String, Object?> r in widget.rows)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: _MessageRow(
                  row: r,
                  skin: skin,
                  contactName:
                      widget.contactNameFor((r['sender'] as String?) ?? ''),
                  onTap: () => widget.onTap(r),
                  onOpenThread: () =>
                      widget.onOpenThread((r['sender'] as String?) ?? ''),
                ),
              ),
        ],
      ),
    );
  }
}

class _BucketHeader extends StatelessWidget {
  const _BucketHeader({
    required this.title,
    required this.caption,
    required this.skin,
    required this.first,
  });

  final String title;
  final String? caption;
  final Skin skin;
  final bool first;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(6, first ? 4 : 18, 6, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Container(
            width: 3,
            height: 12,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              gradient: skin.accentSweep,
            ),
          ),
          const SizedBox(width: 8),
          Text(title.toUpperCase(), style: Typo.label(skin.textDim, size: 10.5)),
          if (caption != null) ...<Widget>[
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                caption!,
                style: Typo.body(skin.textFaint, size: 10.5, height: 1.2),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
          const SizedBox(width: 10),
          Expanded(
            child: Container(
              height: 1,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: <Color>[
                    skin.line,
                    skin.line.withValues(alpha: 0),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({
    required this.row,
    required this.skin,
    required this.onTap,
    this.contactName,
    this.onOpenThread,
    this.onSenderSheet,
    this.selected,
    this.onLongPress,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final VoidCallback onTap;

  /// The phone's name for this sender, when one was resolved. Null keeps the
  /// row exactly as it looked before names existed.
  final String? contactName;

  /// Opens the conversation with this sender. Null while selecting, so the
  /// avatar and the name fall through to the row's selection tap.
  final VoidCallback? onOpenThread;

  /// Opens mute/archive/block for this sender. Null while selecting, for the same
  /// reason.
  final VoidCallback? onSenderSheet;

  /// Null when not in selection mode.
  final bool? selected;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final String category = (row['category'] as String?) ?? 'personal';
    final Color accent = skin.categoryColor(category);
    final String sender = (row['sender'] as String?) ?? '';
    final String body = (row['body'] as String?) ?? '';
    final int receivedAt = (row['received_at'] as num?)?.toInt() ?? 0;
    final bool unread = ((row['read'] as num?)?.toInt() ?? 0) == 0;
    final bool starred = ((row['starred'] as num?)?.toInt() ?? 0) == 1;
    final int liveCodes = ((row['live_codes'] as num?)?.toInt() ?? 0);
    final int? dueAt = (row['next_due_at'] as num?)?.toInt();
    final String? parcel = row['parcel_status'] as String?;
    final String? sim = (row['sim'] as String?)?.trim().isNotEmpty == true
        ? row['sim'] as String
        : null;
    final double? amount = (row['txn_amount'] as num?)?.toDouble();
    final String? direction = row['txn_direction'] as String?;

    final String? name =
        (contactName?.trim().isNotEmpty ?? false) ? contactName!.trim() : null;
    final String display = name ?? senderLabel(sender);

    // One announcement per row. Without this, TalkBack reads the avatar initials
    // as a separate element before the sender ("H D", then "HDFCBK"), and the
    // unread dot is invisible because it is a bare Container.
    final String spoken = <String>[
      display,
      categoryLabel(category),
      if (unread) 'unread' else 'read',
      if (starred) 'starred',
      stampLabel(receivedAt),
      body,
    ].join('. ');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Semantics(
        label: spoken,
        button: true,
        onTap: onTap,
        child: ExcludeSemantics(
          child: Glass(
        radius: 16,
        padding: const EdgeInsets.fromLTRB(12, 12, 14, 12),
        onTap: onTap,
        onLongPress: onLongPress,
        borderColor: selected == true
            ? skin.accent
            : (unread ? accent.withValues(alpha: 0.28) : null),
        glow: selected == true ? skin.accent : null,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            // The avatar is the conversation affordance: same 40x40 disc and
            // the same list height, now with a tooltip and a tap target. The
            // row body keeps opening the single message.
            Tooltip(
              message: 'See all from $display',
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: onOpenThread,
                // A long press on the sender asks what to do about this sender,
                // which is where that question belongs. It is deliberately not on
                // the row body: the body already has a long press for selection.
                onLongPress: onSenderSheet,
                child: SenderAvatar(address: sender, color: accent, size: 40),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Row(
                          children: <Widget>[
                            Flexible(
                              child: _SenderName(
                                name: display,
                                address: name == null ? null : sender,
                                skin: skin,
                                unread: unread,
                                onTap: onOpenThread,
                              ),
                            ),
                            if (starred) ...<Widget>[
                              const SizedBox(width: 5),
                              Icon(Icons.star_rounded, size: 13, color: skin.warning),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        stampLabel(receivedAt),
                        style: Typo.num(
                          skin.textFaint,
                          size: 10.5,
                          weight: FontWeight.w500,
                          tracking: 0,
                        ),
                      ),
                      if (unread) ...<Widget>[
                        const SizedBox(width: 6),
                        GlowDot(color: accent, size: 6),
                      ],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    body,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Typo.body(
                      unread ? skin.text.withValues(alpha: 0.88) : skin.textDim,
                      size: 12.5,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      // The chips wrap inside their own column so a busy row
                      // (category + code + due + parcel + SIM) can never push
                      // the amount off the right edge at large font sizes.
                      Expanded(
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            CategoryChip(category, dense: true),
                            if (liveCodes > 0)
                              _Hint(
                                icon: Icons.password_rounded,
                                label: 'Code',
                                color: skin.accent,
                              ),
                            if (dueAt != null)
                              _Hint(
                                icon: Icons.event_rounded,
                                label: dueLabel(dueAt).replaceAll(' · ', ' '),
                                color: dueAt < DateTime.now().millisecondsSinceEpoch
                                    ? skin.danger
                                    : skin.warning,
                              ),
                            if (parcel != null)
                              _Hint(
                                icon: Icons.local_shipping_rounded,
                                label: parcel.replaceAll('_', ' '),
                                color: skin.accent2,
                              ),
                            if (sim != null)
                              _Hint(
                                icon: Icons.sim_card_outlined,
                                label: sim,
                                color: skin.textFaint,
                              ),
                          ],
                        ),
                      ),
                      if (amount != null) ...<Widget>[
                        const SizedBox(width: 8),
                        Text(
                          '${direction == 'credit' ? '+' : '−'}${money(amount.abs())}',
                          style: Typo.num(
                            direction == 'credit' ? skin.positive : skin.text,
                            size: 13.5,
                            weight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
          ),
        ),
      ),
    );
  }
}

/// The sender line: the saved contact name when there is one, with the raw
/// address in a smaller weight beside it.
///
/// The address stays on the same line on purpose. A second line under the name
/// would add ~14px to every row that has a contact name, and the list's rhythm —
/// and its goldens — depend on every row keeping one height. Inline, the address
/// can disappear into an ellipsis on a narrow phone instead of forcing the row
/// taller. Without a name this returns the exact [Text] the row drew before.
class _SenderName extends StatelessWidget {
  const _SenderName({
    required this.name,
    required this.address,
    required this.skin,
    required this.unread,
    required this.onTap,
  });

  final String name;

  /// Null when the name is not from contacts, or is the address itself.
  final String? address;
  final Skin skin;
  final bool unread;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final TextStyle nameStyle = Typo.body(
      unread ? skin.text : skin.textDim,
      size: 14,
      weight: unread ? FontWeight.w700 : FontWeight.w500,
      height: 1.2,
    );
    final bool showAddress =
        address != null && address!.isNotEmpty && address != name;
    // One rich line instead of two flexible halves: on a wide rail the old
    // name/address split only got half the row and pushed the timestamp into
    // the middle. A single ellipsizing line keeps the address beside the name
    // and lets the row's Expanded area own the whole width.
    return _makeTappable(
      showAddress
          ? Text.rich(
              TextSpan(children: <InlineSpan>[
                TextSpan(text: name, style: nameStyle),
                TextSpan(
                  text: '  $address',
                  style: Typo.body(skin.textFaint, size: 10.5, height: 1.2),
                ),
              ]),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            )
          : Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: nameStyle,
            ),
      onTap,
    );
  }

  /// A tap on the name opens the conversation; the opaque hit test keeps the
  /// target the width of the text rather than a hairline of glyphs.
  static Widget _makeTappable(Widget child, VoidCallback? onTap) {
    if (onTap == null) return child;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: child,
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({required this.icon, required this.label, required this.color});

  final IconData icon;
  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 10, color: color),
          const SizedBox(width: 3),
          Text(label, style: Typo.body(color, size: 10, height: 1.2, weight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class _Footer extends StatelessWidget {
  const _Footer({
    required this.loadingMore,
    required this.shown,
    required this.total,
    required this.skin,
  });

  final bool loadingMore;
  final int shown;
  final int total;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    if (shown >= total) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Center(
          child: Text(
            total == 0 ? '' : '$total messages · end of list',
            style: Typo.body(skin.textFaint, size: 11),
          ),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Center(
        child: loadingMore
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : Text(
                '$shown of $total loaded',
                style: Typo.body(skin.textFaint, size: 11),
              ),
      ),
    );
  }
}

/// The sender's display name, derived from a DLT header where possible.
String senderLabel(String address) {
  if (address.isEmpty) return 'Unknown';
  final RegExpMatch? shortcode = RegExp(r'^(?:[A-Z]{2})-([A-Z0-9]+)$').firstMatch(address);
  if (shortcode != null) {
    final String name = shortcode.group(1)!;
    return _pretty(name);
  }
  final String digits = address.replaceAll(RegExp(r'\D'), '');
  if (digits.length >= 10) return address;
  return _pretty(address);
}

String _pretty(String value) {
  // Short all-caps tokens are DLT entity codes (HDFCBK, ICICIB, SBININ). They are
  // already the recognisable form; title-casing them, or trimming a character to
  // look like a "stem", produces something no bank ever called itself.
  if (value.length <= 8 && value == value.toUpperCase()) return value;
  return titleCase(value);
}

// ---------------------------------------------------------------------------
// Detail
// ---------------------------------------------------------------------------

class MessageDetailScreen extends StatefulWidget {
  const MessageDetailScreen({super.key, required this.state, required this.message});

  final AppState state;
  final Map<String, Object?> message;

  @override
  State<MessageDetailScreen> createState() => _MessageDetailScreenState();
}

class _MessageDetailScreenState extends State<MessageDetailScreen> {
  late Map<String, Object?> _message;
  List<UserRule> _rules = <UserRule>[];
  Classification? _verdict;
  Map<String, Object?>? _txn;

  /// How many live messages this sender has, shown on the "view all" row.
  int _senderCount = 0;

  /// Native delivery state for an outgoing message, when recorded.
  String? _deliveryStatus;

  @override
  void initState() {
    super.initState();
    _message = Map<String, Object?>.from(widget.message);
    _load();
  }

  Future<void> _load() async {
    final int id = (_message['id']! as num).toInt();
    final String sender = (_message['sender'] as String?) ?? '';
    final List<UserRule> rules = await widget.state.store.userRules();
    final Map<String, Object?>? txn = await widget.state.store.transactionFor(id);
    final int senderCount = sender.trim().isEmpty
        ? 0
        : await widget.state.store.senderMessageCount(sender);
    String? delivery;
    if ('${_message['direction'] ?? 'in'}' == 'out') {
      final String key = '${_message['external_id'] ?? ''}';
      if (key.isNotEmpty) {
        delivery = await widget.state.bridge.deliveryStatus(key);
      }
    }
    if (!mounted) return;
    setState(() {
      _rules = rules;
      _txn = txn;
      _senderCount = senderCount;
      _deliveryStatus = delivery;
      _verdict = widget.state.engine.classify(
        sender,
        (_message['body'] as String?) ?? '',
        userRules: rules,
      );
    });
  }

  Future<void> _shareMessage() async {
    final String body = '${_message['body'] ?? ''}';
    await widget.state.bridge.shareText(
      body,
      subject: 'Message from ${senderLabel('${_message['sender'] ?? ''}')}',
    );
  }

  Future<void> _forwardMessage() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => ComposeScreen(
          state: widget.state,
          initialBody: '${_message['body'] ?? ''}',
        ),
      ),
    );
  }

  Future<void> _markUnread() async {
    await widget.state.store.markRead((_message['id']! as num).toInt(), read: false);
    await widget.state.refreshCounts();
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _addReminderFromMessage() async {
    final String sender = '${_message['sender'] ?? ''}';
    final String body = '${_message['body'] ?? ''}';
    final int receivedAt = ((_message['received_at'] as num?) ?? 0).toInt();
    final Reminder? parsed =
        extractReminder(body, nowMs: receivedAt, category: '${_message['category'] ?? 'personal'}');
    final TextEditingController titleC = TextEditingController(
      text: parsed?.title ?? 'Follow up: ${senderLabel(sender)}',
    );
    final TextEditingController noteC = TextEditingController(text: body);
    DateTime when = DateTime.now().add(const Duration(days: 1));
    int leadMinutes = 1440;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setInner) => AlertDialog(
          title: const Text('Add reminder'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: titleC,
                  autofocus: true,
                  decoration: const InputDecoration(labelText: 'Reminder name'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: noteC,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(labelText: 'Notes (from this SMS)'),
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Text(absoluteTime(when.millisecondsSinceEpoch),
                        style: const TextStyle(fontSize: 12)),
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
                      child: const Text('Change date'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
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
    if (ok == true && titleC.text.trim().isNotEmpty) {
      final DateTime due = DateTime(when.year, when.month, when.day, 9);
      await widget.state.store.addManualReminder(
        title: titleC.text.trim(),
        dueAt: due.millisecondsSinceEpoch,
        notes: noteC.text.trim().isEmpty ? null : noteC.text.trim(),
        messageId: (_message['id']! as num).toInt(),
        leadMinutes: leadMinutes,
      );
      await widget.state.scheduleReminders();
      await widget.state.refreshCounts();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Reminder added · see it in Tracker')),
      );
    }
    titleC.dispose();
    noteC.dispose();
  }

  /// Open the whole conversation with this message's sender. The detail screen
  /// shows one SMS; the owner needs a way from it to every other SMS the same
  /// sender wrote.
  Future<void> _openSenderThread() async {
    final String sender = '${_message['sender'] ?? ''}'.trim();
    if (sender.isEmpty) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) =>
            SenderThreadScreen(state: widget.state, address: sender),
      ),
    );
  }

  Future<void> _correct(String category) async {
    final int threadId = ((_message['thread_id'] as num?) ?? 0).toInt();
    await widget.state.store.correctThread(threadId, category);
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Moved to ${categoryLabel(category)}. Future messages from this sender follow it.'),
      ),
    );
  }

  Future<void> _delete() async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Hide this message?'),
        content: const Text(
          'It leaves SMSGrid. The copy in your phone\'s SMS app is untouched, and a re-sync will not bring it back.',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Hide')),
        ],
      ),
    );
    if (ok != true) return;
    await widget.state.store.deleteMessage((_message['id']! as num).toInt());
    await widget.state.refreshCounts();
    unawaited(widget.state.dismissConversationNotification('${_message['sender'] ?? ''}'));
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  /// Put the link itself on the clipboard without opening anything.
  Future<void> _copyLink(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Link copied')),
    );
  }

  /// Copy the PNR (when the text has one) and then open [url].
  ///
  /// The PNR is copied before the browser launches: the operator's site asks
  /// for it immediately, so the user only has to paste. If the phone cannot
  /// open the link, the PNR stays on the clipboard and a note says so.
  Future<void> _openLink(String url, String? pnr) async {
    final bool hasPnr = pnr != null && pnr.isNotEmpty;
    if (hasPnr) {
      await Clipboard.setData(ClipboardData(text: pnr));
    }
    bool opened = false;
    try {
      final Uri uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
      }
    } catch (_) {
      opened = false;
    }
    if (!mounted) return;
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    if (opened) {
      if (hasPnr) {
        messenger.showSnackBar(
          SnackBar(content: Text('PNR $pnr copied — paste it on the site')),
        );
      }
    } else if (hasPnr) {
      messenger.showSnackBar(
        SnackBar(content: Text('Could not open the link — PNR $pnr is copied')),
      );
    } else {
      await Clipboard.setData(ClipboardData(text: url));
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not open the link — link copied instead')),
      );
    }
  }

  Future<void> _block() async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: const Text('Block this sender?'),
        content: const Text(
          'Everything from this sender moves to Spam, and a rule is saved so new messages land there too.',
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Block')),
        ],
      ),
    );
    if (ok != true) return;
    await widget.state.store.blockThread(((_message['thread_id'] as num?) ?? 0).toInt());
    await widget.state.refreshSuppressedSenders();
    await widget.state.refreshCounts();
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final String category = (_message['category'] as String?) ?? 'personal';
    final Color accent = skin.categoryColor(category);
    final String sender = (_message['sender'] as String?) ?? '';
    final String body = (_message['body'] as String?) ?? '';
    final int receivedAt = (_message['received_at'] as num?)?.toInt() ?? 0;
    final double confidence = ((_message['confidence'] as num?) ?? 0).toDouble();
    final bool starred = ((_message['starred'] as num?)?.toInt() ?? 0) == 1;
    final int? dueAt = (_message['next_due_at'] as num?)?.toInt();
    final int? codeExpiry = (_message['next_code_expiry'] as num?)?.toInt();
    final double? amount = (_message['txn_amount'] as num?)?.toDouble();
    final Reminder? parsed = extractReminder(body, nowMs: receivedAt);
    final Reminder? ticket =
        parsed != null && parsed.kind == 'travel' ? parsed : null;
    final String? direction = _message['txn_direction'] as String?;
    final List<String> foundLinks = extractLinks(body);
    final String? pnr = extractPnr(body);
    // A booking message with a PNR but no operator link still gets the PNR
    // enquiry page as a clearly labelled suggestion, never a surprise jump.
    final List<({String url, bool fromMessage})> linkItems =
        <({String url, bool fromMessage})>[
      for (final String url in foundLinks) (url: url, fromMessage: true),
      if (foundLinks.isEmpty && pnr != null)
        (url: pnrEnquiryUrl(pnr), fromMessage: false),
    ];

    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 16, 6),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        senderLabel(sender),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.title(skin.text, size: 17),
                      ),
                    ),
                    RoundButton(
                      icon: starred ? Icons.star_rounded : Icons.star_border_rounded,
                      color: starred ? skin.warning : null,
                      tooltip: starred ? 'Unstar' : 'Star',
                      onPressed: () async {
                        final bool next = !starred;
                        await widget.state.store.setStarred((_message['id']! as num).toInt(), next);
                        setState(() => _message['starred'] = next ? 1 : 0);
                        await _load();
                      },
                    ),
                    PopupMenuButton<String>(
                      tooltip: 'More',
                      color: skin.surface,
                      icon: Icon(Icons.more_horiz_rounded, color: skin.textDim),
                      onSelected: (String value) {
                        switch (value) {
                          case 'thread':
                            _openSenderThread();
                          case 'copy':
                            Clipboard.setData(ClipboardData(text: body));
                          case 'share':
                            _shareMessage();
                          case 'forward':
                            _forwardMessage();
                          case 'reminder':
                            _addReminderFromMessage();
                          case 'unread':
                            _markUnread();
                          case 'block':
                            _block();
                          case 'delete':
                            _delete();
                        }
                      },
                      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                        PopupMenuItem<String>(
                          value: 'thread',
                          child: Text(
                            sender.trim().isEmpty
                                ? 'View all from sender'
                                : 'All messages from ${senderLabel(sender)}',
                          ),
                        ),
                        const PopupMenuItem<String>(value: 'reminder', child: Text('Add reminder')),
                        const PopupMenuItem<String>(value: 'share', child: Text('Share')),
                        const PopupMenuItem<String>(value: 'forward', child: Text('Forward')),
                        const PopupMenuItem<String>(value: 'copy', child: Text('Copy text')),
                        const PopupMenuItem<String>(value: 'unread', child: Text('Mark unread')),
                        const PopupMenuItem<String>(value: 'block', child: Text('Block sender')),
                        const PopupMenuItem<String>(value: 'delete', child: Text('Hide message')),
                      ],
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                  children: <Widget>[
                    Glass(
                      padding: const EdgeInsets.all(18),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              CategoryChip(category),
                              const Spacer(),
                              Text(
                                absoluteTime(receivedAt),
                                style: Typo.body(skin.textFaint, size: 11.5),
                              ),
                            ],
                          ),
                          const SizedBox(height: 14),
                          SelectableText(
                            body,
                            style: Typo.body(skin.text, size: 15, height: 1.55),
                          ),
                          const SizedBox(height: 16),
                          Row(
                            children: <Widget>[
                              RingProgress(
                                value: confidence,
                                color: accent,
                                size: 34,
                                stroke: 3,
                                child: Text(
                                  '${(confidence * 100).round()}',
                                  style: Typo.num(accent, size: 10, weight: FontWeight.w700),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  'Classification confidence',
                                  style: Typo.body(skin.textDim, size: 12, height: 1.4),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                      child: Wrap(
                        spacing: 14,
                        runSpacing: 8,
                        children: <Widget>[
                          _MetaItem(
                            icon: Icons.schedule_rounded,
                            label: absoluteTime(receivedAt),
                            skin: skin,
                          ),
                          if ('${_message['sim'] ?? ''}'.trim().isNotEmpty)
                            _MetaItem(
                              icon: Icons.sim_card_outlined,
                              label: '${_message['sim']}',
                              skin: skin,
                            ),
                          _MetaItem(
                            icon: '${_message['direction'] ?? 'in'}' == 'out'
                                ? Icons.north_east_rounded
                                : Icons.south_west_rounded,
                            label: '${_message['direction'] ?? 'in'}' == 'out'
                                ? 'Sent'
                                : 'Received',
                            skin: skin,
                          ),
                          if ('${_message['direction'] ?? 'in'}' == 'out')
                            _MetaItem(
                              icon: Icons.done_all_rounded,
                              label: _deliveryLabel(_deliveryStatus),
                              color: _deliveryStatus == 'failed'
                                  ? skin.danger
                                  : _deliveryStatus == 'delivered'
                                      ? skin.positive
                                      : skin.textDim,
                              skin: skin,
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      onTap: sender.trim().isEmpty ? null : _openSenderThread,
                      child: Row(
                        children: <Widget>[
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              color: skin.accent.withValues(alpha: 0.12),
                              border: Border.all(
                                color: skin.accent.withValues(alpha: 0.25),
                              ),
                            ),
                            child: Icon(Icons.forum_outlined, size: 17, color: skin.accent),
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  sender.trim().isEmpty
                                      ? 'View all messages from sender'
                                      : 'View all from ${senderLabel(sender)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Typo.body(skin.text, size: 12.5,
                                      weight: FontWeight.w600),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _senderCount > 1
                                      ? '$_senderCount messages in this conversation'
                                      : 'Open this sender\'s conversation',
                                  style: Typo.body(skin.textFaint, size: 11),
                                ),
                              ],
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, size: 18, color: skin.accent),
                        ],
                      ),
                    ),
                    if (linkItems.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 18),
                      SectionHeader(
                        title: foundLinks.isEmpty
                            ? 'PNR enquiry'
                            : 'Links in this message',
                        caption: foundLinks.isEmpty
                            ? 'No link in this message. Opening PNR enquiry copies PNR $pnr first.'
                            : pnr == null
                                ? 'A link was detected in this message. Copy it, or open it in your browser.'
                                : 'A link was detected in this message. Copy it, or open it — opening copies PNR $pnr first.',
                      ),
                      for (final ({String url, bool fromMessage}) item
                          in linkItems)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Glass(
                            radius: 16,
                            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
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
                                        color: skin.accent
                                            .withValues(alpha: 0.12),
                                        border: Border.all(
                                          color: skin.accent
                                              .withValues(alpha: 0.25),
                                        ),
                                      ),
                                      child: Icon(Icons.link_rounded,
                                          size: 17, color: skin.accent),
                                    ),
                                    const SizedBox(width: 11),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            item.fromMessage
                                                ? linkHost(item.url)
                                                : 'PNR enquiry · indianrail.gov.in',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Typo.body(skin.text,
                                                size: 13,
                                                weight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            item.url,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Typo.body(skin.textFaint,
                                                size: 11),
                                          ),
                                          if (pnr != null) ...<Widget>[
                                            const SizedBox(height: 3),
                                            Text(
                                              'Opening copies PNR $pnr',
                                              style: Typo.body(skin.warning,
                                                  size: 10.5,
                                                  weight: FontWeight.w600),
                                            ),
                                          ],
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 9),
                                Row(
                                  children: <Widget>[
                                    Icon(
                                      item.fromMessage
                                          ? Icons.check_circle_rounded
                                          : Icons.info_outline_rounded,
                                      size: 12,
                                      color: item.fromMessage
                                          ? skin.accent
                                          : skin.textFaint,
                                    ),
                                    const SizedBox(width: 4),
                                    Expanded(
                                      child: Text(
                                        item.fromMessage
                                            ? 'LINK DETECTED'
                                            : 'SUGGESTED PNR LINK',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Typo.label(
                                          item.fromMessage
                                              ? skin.accent
                                              : skin.textFaint,
                                          size: 9.5,
                                        ),
                                      ),
                                    ),
                                    OutlinedButton.icon(
                                      key: const Key('message-link-copy'),
                                      onPressed: () => _copyLink(item.url),
                                      icon: const Icon(
                                          Icons.content_copy_rounded,
                                          size: 13),
                                      label: const Text('Copy link'),
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(0, 34),
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10),
                                        visualDensity: VisualDensity.compact,
                                        textStyle: Typo.body(skin.text, size: 11.5,
                                            weight: FontWeight.w600),
                                      ),
                                    ),
                                    const SizedBox(width: 7),
                                    FilledButton.tonalIcon(
                                      key: const Key('message-link-open'),
                                      onPressed: () => _openLink(item.url, pnr),
                                      icon: const Icon(
                                          Icons.open_in_new_rounded,
                                          size: 13),
                                      label: const Text('Open'),
                                      style: FilledButton.styleFrom(
                                        minimumSize: const Size(0, 34),
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10),
                                        visualDensity: VisualDensity.compact,
                                        textStyle: Typo.body(skin.text, size: 11.5,
                                            weight: FontWeight.w600),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                    if (codeExpiry != null ||
                        dueAt != null ||
                        amount != null ||
                        ticket != null) ...<Widget>[
                      const SizedBox(height: 18),
                      const SectionHeader(title: 'What it contains'),
                      if (ticket != null) _TravelTicketCard(ticket: ticket, skin: skin),
                      if (codeExpiry != null)
                        _EntityCard(
                          icon: Icons.password_rounded,
                          color: skin.accent,
                          title: 'One-time code',
                          detail: codeExpiry > DateTime.now().millisecondsSinceEpoch
                              ? 'Valid until ${clockTime(codeExpiry)}'
                              : 'Expired ${clockTime(codeExpiry)}',
                          skin: skin,
                          action: FilledButton.tonal(
                            onPressed: () async {
                              final RegExpMatch? m = RegExp(r'\b(\d{4,8})\b').firstMatch(body);
                              if (m == null) return;
                              await Clipboard.setData(ClipboardData(text: m.group(1)!));
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(content: Text('Copied ${m.group(1)}')),
                              );
                            },
                            child: const Text('Copy'),
                          ),
                        ),
                      if (amount != null)
                        _EntityCard(
                          icon: direction == 'credit'
                              ? Icons.south_west_rounded
                              : Icons.north_east_rounded,
                          color: direction == 'credit' ? skin.positive : skin.accent2,
                          title: _moneyTitle(direction ?? 'debit', amount),
                          detail: _moneyDetail(),
                          skin: skin,
                        ),
                      if (dueAt != null)
                        _EntityCard(
                          icon: Icons.event_rounded,
                          color: dueAt < DateTime.now().millisecondsSinceEpoch
                              ? skin.danger
                              : skin.warning,
                          title: 'Reminder · ${dueLabel(dueAt)}',
                          detail: absoluteTime(dueAt),
                          skin: skin,
                        ),
                    ],
                    const SizedBox(height: 18),
                    const SectionHeader(
                      title: 'Why it landed here',
                      caption: 'The evidence the classifier used, in order.',
                    ),
                    Glass(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            _verdict?.reason ?? 'No evidence recorded.',
                            style: Typo.body(skin.textDim, size: 12.5, height: 1.5),
                          ),
                          if (_verdict != null && _verdict!.evidence.isNotEmpty) ...<Widget>[
                            const SizedBox(height: 12),
                            for (final Evidence e in _verdict!.evidence.take(6))
                              Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      margin: const EdgeInsets.only(top: 1, right: 8),
                                      decoration: BoxDecoration(
                                        color: skin.categoryColor(e.category).withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Text(
                                        e.kind,
                                        style: Typo.body(
                                          skin.categoryColor(e.category),
                                          size: 9.5,
                                          weight: FontWeight.w600,
                                          height: 1.1,
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        '${e.match}  ${e.weight > 0 ? '+' : ''}${e.weight}',
                                        style: Typo.code(skin.textDim, size: 11, weight: FontWeight.w400),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ],
                      ),
                    ),
                    // Highlight the score bars so the weighting is legible at a
                    // glance instead of a wall of numbers.
                    if (_verdict != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Glass(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            for (final String category in kCategoryOrder)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Row(
                                  children: <Widget>[
                                    SizedBox(
                                      width: 74,
                                      child: Text(
                                        categoryLabel(category),
                                        style: Typo.body(skin.textDim, size: 11),
                                      ),
                                    ),
                                    Expanded(
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(3),
                                        child: LinearProgressIndicator(
                                          value: _scoreFraction(category),
                                          minHeight: 5,
                                          backgroundColor: skin.line,
                                          valueColor: AlwaysStoppedAnimation<Color>(
                                            skin.categoryColor(category),
                                          ),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    SizedBox(
                                      width: 34,
                                      child: Text(
                                        _verdict!.scores[category]?.toStringAsFixed(1) ?? '0.0',
                                        textAlign: TextAlign.right,
                                        style: Typo.num(skin.textFaint, size: 10.5),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    const SectionHeader(title: 'Move this conversation'),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: <Widget>[
                        for (final String c in kCategoryOrder)
                          FilterPill(
                            label: categoryLabel(c),
                            selected: c == category,
                            color: skin.categoryColor(c),
                            onTap: c == category ? () {} : () => _correct(c),
                          ),
                      ],
                    ),
                    if (_rules.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(
                        '${_rules.length} of your own rules are applied before the shipped table.',
                        style: Typo.body(skin.textFaint, size: 11.5),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// "Spent ₹100 on a credit card" reads better than "Debit ₹100".
  String _deliveryLabel(String? status) {
    switch (status) {
      case 'delivered':
        return 'Delivered';
      case 'sent':
        return 'Sent';
      case 'failed':
        return 'Failed to send';
      case 'sending':
        return 'Sending…';
      default:
        return 'Sent';
    }
  }

  String _moneyTitle(String direction, double amount) {
    final String kind = (_txn?['kind'] as String?) ?? 'spend';
    final String instrument = (_txn?['instrument'] as String?) ?? '';
    switch (kind) {
      case 'card_payment':
        return 'Paid ${money(amount)} to card';
      case 'loan_payment':
        return 'Loan payment ${money(amount)}';
      case 'wallet_topup':
        return '${money(amount)} added to wallet';
      case 'income':
        return 'Received ${money(amount)}';
      case 'refund':
        return 'Refund ${money(amount)}';
      case 'withdrawal':
        return 'Withdrew ${money(amount)}';
    }
    if (instrument == 'credit_card' || instrument == 'debit_card') {
      return 'Spent ${money(amount)}';
    }
    return '${direction == 'credit' ? 'Received' : 'Paid'} ${money(amount)}';
  }

  /// The instrument, the rail, and — separately — a limit, a balance or a due.
  String _moneyDetail() {
    final Map<String, Object?>? txn = _txn;
    if (txn == null) return 'Parsed from this message into your passbook';
    final List<String> parts = <String>[];
    final String instrument = (txn['instrument'] as String?) ?? '';
    final String? method = txn['method'] as String?;
    if (instrument.isNotEmpty && instrument != 'unknown') {
      parts.add(<String, String>{
        'credit_card': 'Credit card',
        'debit_card': 'Debit card',
        'account': 'Bank account',
        'wallet': 'Wallet',
        'upi': 'UPI',
      }[instrument] ?? instrument);
    }
    if (method != null && method.isNotEmpty) parts.add(method.replaceAll('_', ' '));
    final double? limit = (txn['available_limit'] as num?)?.toDouble();
    final double? balance = (txn['balance'] as num?)?.toDouble();
    final double? due = (txn['due_amount'] as num?)?.toDouble();
    if (limit != null) parts.add('${money(limit)} limit left');
    if (balance != null) parts.add('${money(balance)} balance');
    if (due != null) parts.add('${money(due)} due');
    return parts.isEmpty ? 'Parsed from this message into your passbook' : parts.join(' · ');
  }

  double _scoreFraction(String category) {
    final Map<String, double> scores = _verdict?.scores ?? <String, double>{};
    double peak = 0;
    for (final double value in scores.values) {
      if (value > peak) peak = value;
    }
    if (peak <= 0) return 0;
    return ((scores[category] ?? 0) / peak).clamp(0.0, 1.0);
  }
}

class _MetaItem extends StatelessWidget {
  const _MetaItem({
    required this.icon,
    required this.label,
    required this.skin,
    this.color,
  });

  final IconData icon;
  final String label;
  final Skin skin;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 13, color: color ?? skin.textFaint),
        const SizedBox(width: 4),
        Text(label,
            style: Typo.body(color ?? skin.textDim, size: 11, height: 1.3)),
      ],
    );
  }
}

/// Every ticket field the IRCTC (or other rail/bus) message carried, each
/// with its own explicit label. A coach code such as S1/A3/B2 is shown as
/// "Coach", never mixed into the seat number.
class _TravelTicketCard extends StatelessWidget {
  const _TravelTicketCard({required this.ticket, required this.skin});

  final Reminder ticket;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    final List<(String, String)> rows = <(String, String)>[];
    void add(String label, String? value) {
      final String v = (value ?? '').trim();
      if (v.isNotEmpty) rows.add((label, v));
    }

    add('PNR', ticket.pnr);
    final String train = <String>[
      if ((ticket.trainNo ?? '').trim().isNotEmpty) ticket.trainNo!.trim(),
      if ((ticket.trainName ?? '').trim().isNotEmpty) ticket.trainName!.trim(),
    ].join(' ');
    add('Train', train);
    add('Class', ticket.travelClass);
    add('Coach', ticket.coach);
    add('Seat', ticket.seat);
    add('Berth', ticket.berth);
    add(
      'Boarding point',
      (ticket.boardingPoint ?? '').trim().isEmpty
          ? null
          : railStationName(ticket.boardingPoint),
    );
    final String fromName = railStationName(ticket.fromStation);
    final String toName = railStationName(ticket.toStation);
    if (fromName.isNotEmpty && toName.isNotEmpty) {
      add('Route', '$fromName → $toName');
    } else if (fromName.isNotEmpty) {
      add('From', fromName);
    } else if (toName.isNotEmpty) {
      add('To', toName);
    }
    final int? due = ticket.dueAt;
    if (due != null) add('Departs', istDateTimeLabel(due));
    add('Ticket status', ticket.ticketStatus);
    add('Chart', ticket.chartStatus);
    if (rows.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Glass(
        radius: 16,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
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
                    color: skin.warning.withValues(alpha: 0.12),
                    border: Border.all(
                      color: skin.warning.withValues(alpha: 0.25),
                    ),
                  ),
                  child: Icon(
                    Icons.confirmation_number_rounded,
                    size: 16,
                    color: skin.warning,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    'Ticket details',
                    style: Typo.body(
                      skin.text,
                      size: 13.5,
                      weight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            for (final (String label, String value) in rows)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SizedBox(
                      width: 104,
                      child: Text(
                        label,
                        style: Typo.body(
                          skin.textFaint,
                          size: 11.5,
                          weight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        value,
                        style: Typo.body(
                          skin.text,
                          size: 12,
                          weight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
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

class _EntityCard extends StatelessWidget {
  const _EntityCard({
    required this.icon,
    required this.color,
    required this.title,
    required this.detail,
    required this.skin,
    this.action,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String detail;
  final Skin skin;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Glass(
        radius: 16,
        padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
        child: Row(
          children: <Widget>[
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                color: color.withValues(alpha: 0.12),
                border: Border.all(color: color.withValues(alpha: 0.25)),
              ),
              child: Icon(icon, size: 16, color: color),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(title, style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(detail, style: Typo.body(skin.textFaint, size: 11.5)),
                ],
              ),
            ),
            ?action,
          ],
        ),
      ),
    );
  }
}

/// One row of the sender sheet: an icon, a promise, and a tap.
///
/// The caption is not decoration. "Block" alone does not say that the messages
/// also stop arriving, and "Archive" alone does not say the mail is still there —
/// both are the difference between a reversible nudge and a decision the owner
/// regrets. Destructive keeps the block row in the warning colour without turning
/// it into a red button, because it is still undoable from the snackbar.
class _SheetAction extends StatelessWidget {
  const _SheetAction({
    required this.icon,
    required this.title,
    required this.caption,
    required this.skin,
    required this.onTap,
    this.destructive = false,
  });

  final IconData icon;
  final String title;
  final String caption;
  final Skin skin;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final Color tint = destructive ? skin.danger : skin.accent;
    return Semantics(
      button: true,
      label: '$title. $caption',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
          child: Row(
            children: <Widget>[
              Icon(icon, size: 20, color: tint),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(title,
                        style: Typo.body(skin.text,
                            size: 13.5, weight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(caption,
                        style: Typo.body(skin.textFaint, size: 11, height: 1.35)),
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
