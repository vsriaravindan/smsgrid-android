/// Blocked senders: the list that makes a block undoable.
///
/// `blockThread` used to be one-way. It set `threads.blocked = 1`, stamped the
/// thread `spam` and wrote a sender rule, and then the sender vanished from the
/// inbox with nothing anywhere in the app saying they had been blocked or how to
/// get them back. `unblockThread` existed but no screen called it, so the only
/// way out was to uninstall.
///
/// This is that screen, and it is deliberately the smallest thing that answers
/// "who did I block, and can I have them back": one row per sender, the number
/// of messages that come back with them, and an Unblock button.
library;

// ignore_for_file: deprecated_member_use
// Same suppression as every other UI file: `package:flutter/material.dart` is
// deprecated in favour of a successor package newer than this app's dependency
// floor.
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart' show senderLabel;
import 'shell.dart';

/// The name to print for a blocked thread.
///
/// A saved contact name beats the prettified DLT label, which beats the raw
/// address — but never an empty string. A row with no title is a row the owner
/// cannot recognise, which is the whole failure this screen exists to fix.
String blockedSenderName(Map<String, Object?> row, {String? contactName}) {
  final String name = contactName?.trim() ?? '';
  if (name.isNotEmpty) return name;
  final String stored = '${row['name'] ?? ''}'.trim();
  if (stored.isNotEmpty) return stored;
  final String address = '${row['address'] ?? ''}'.trim();
  if (address.isEmpty) return 'Unknown sender';
  return senderLabel(address);
}

/// "blocked today", "blocked yesterday", "blocked on 3 December".
///
/// `dayLabel` is the app's one answer to "which day was this", but it speaks in
/// titles — "Today", "Yesterday", "3 December" — because it is also a section
/// heading. Dropped into a sentence unchanged it produced "blocked on Today",
/// which reads as a date that does not exist: "on" wants a date, and a
/// capitalised bare weekday is a heading, not a word in a sentence.
///
/// So the label stays the single source of the day, and only the sentence around
/// it changes: the two relative words lose their "on" and their capital, anything
/// with a date in it keeps both. No second notion of time is introduced here.
String blockedWhenPhrase(String dayLabelText) {
  switch (dayLabelText) {
    case 'Today':
      return 'today';
    case 'Yesterday':
      return 'yesterday';
    default:
      return 'on $dayLabelText';
  }
}

/// The caption under a blocked sender: what comes back, and since when.
///
/// Both halves matter. The count is the promise that unblocking does something;
/// the date is how the owner recognises *which* block this was, because a number
/// and a name are often all they ever saw.
String blockedSenderCaption(
  Map<String, Object?> row, {
  int? nowMs,
}) {
  final int count = ((row['message_count'] as num?) ?? 0).toInt();
  final int? blockedAt = (row['blocked_at'] as num?)?.toInt();
  final String messages = '$count ${count == 1 ? 'message' : 'messages'}';
  if (blockedAt == null || blockedAt <= 0) return messages;
  final String when = blockedWhenPhrase(dayLabel(blockedAt, nowMs: nowMs));
  return '$messages · blocked $when';
}

/// What the SnackBar says after a row is restored, with what came back.
String unblockedMessage(String name, int messageCount) {
  final String messages = '$messageCount ${messageCount == 1 ? 'message' : 'messages'}';
  return messageCount > 0 ? '$name unblocked · $messages back' : '$name unblocked';
}

class SendersScreen extends StatefulWidget {
  const SendersScreen({super.key, required this.state});

  final AppState state;

  @override
  State<SendersScreen> createState() => _SendersScreenState();
}

class _SendersScreenState extends State<SendersScreen> {
  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  bool _loading = true;

  /// Ids currently being restored, so a second tap cannot race the first and
  /// unblock a thread twice or leave a row half-drawn.
  final Set<int> _busy = <int>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store.blockedThreads();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _loading = false;
    });
    // Contact names are a provider query per address, so they are asked for
    // after the rows are already on screen rather than before.
    await widget.state
        .resolveContactNames(<String>[for (final Map<String, Object?> r in rows) '${r['address'] ?? ''}']);
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _unblock(Map<String, Object?> row) async {
    final int id = ((row['id'] as num?) ?? 0).toInt();
    if (id == 0 || !_busy.add(id)) return;
    final String name = blockedSenderName(
      row,
      contactName: widget.state.contactNameFor('${row['address'] ?? ''}'),
    );
    final int count = ((row['message_count'] as num?) ?? 0).toInt();
    try {
      await widget.state.store.unblockThread(id);
      if (!mounted) return;
      setState(() => _rows = <Map<String, Object?>>[
            for (final Map<String, Object?> r in _rows)
              if (((r['id'] as num?) ?? 0).toInt() != id) r,
          ]);
      // Counts are read by the inbox, the tabs and this screen's own Settings
      // row; a stale number here is how "unblocked" looks like it did nothing.
      await widget.state.refreshCounts();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(unblockedMessage(name, count))),
      );
    } finally {
      _busy.remove(id);
    }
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
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text('Blocked senders',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.title(skin.text, size: 17)),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 2, 16, 10),
                child: Text(
                  _rows.isEmpty
                      ? 'Nobody is blocked.'
                      : '${_rows.length} ${_rows.length == 1 ? 'sender' : 'senders'} · '
                          'unblocking puts their messages back and stops treating them as spam.',
                  style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _rows.isEmpty
                        ? const EmptyState(
                            icon: Icons.shield_outlined,
                            title: 'Nothing blocked',
                            message: 'A sender you block stops appearing in the inbox and '
                                'stops setting off alarms. If you change your mind, they '
                                'are listed here and one tap brings them back.',
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: _rows.length,
                            separatorBuilder: (BuildContext _, int _) =>
                                const SizedBox(height: 10),
                            itemBuilder: (BuildContext context, int i) {
                              final Map<String, Object?> row = _rows[i];
                              return _BlockedRow(
                                row: row,
                                skin: skin,
                                busy: _busy.contains(((row['id'] as num?) ?? 0).toInt()),
                                onUnblock: () => _unblock(row),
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

class _BlockedRow extends StatelessWidget {
  const _BlockedRow({
    required this.row,
    required this.skin,
    required this.busy,
    required this.onUnblock,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool busy;
  final VoidCallback onUnblock;

  @override
  Widget build(BuildContext context) {
    final String address = '${row['address'] ?? ''}';
    final int count = ((row['message_count'] as num?) ?? 0).toInt();
    final String caption = blockedSenderCaption(row);
    // The block is what put them here, so the avatar keeps the spam colour they
    // were given — the row reads as "this is the spam one" at a glance.
    final Color tint = skin.categoryColor('spam');

    return Glass(
      padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
      child: Row(
        children: <Widget>[
          SenderAvatar(address: address, color: tint, size: 38),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  blockedSenderName(row),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.textFaint, size: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // A plain text button, not an icon: "Unblock" is the one action here
          // and it should not need to be discovered through a tooltip. The
          // spoken label names the sender, because a screen reader walking a
          // list of eight identical "Unblock" buttons tells you nothing about
          // which one you are about to press.
          Semantics(
            button: true,
            label: 'Unblock ${blockedSenderName(row)}, $count '
                '${count == 1 ? 'message' : 'messages'}',
            excludeSemantics: true,
            onTap: busy ? null : onUnblock,
            child: TextButton(
              onPressed: busy ? null : onUnblock,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 36),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                foregroundColor: skin.accent,
              ),
              child: Text(
                busy ? 'Restoring…' : 'Unblock',
                style: Typo.body(skin.accent, size: 12, weight: FontWeight.w600),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
