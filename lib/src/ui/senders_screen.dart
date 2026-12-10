/// Senders the app is quieting, and the one tap that undoes it.
///
/// Three flags, one list. Blocking used to be a one-way door: `blockThread` set a
/// row, stamped the thread spam and wrote a learned rule, and then the sender
/// vanished from the inbox with nothing anywhere saying they had been blocked or
/// how to get them back. Mute and archive had the same problem more quietly — a
/// muted bank stopped alarming, an archived sender left the list, both invisibly.
///
/// So this screen answers one question — "who am I not seeing, and why" — and puts
/// the undo beside the reason. It is deliberately not a general sender browser;
/// the inbox is that.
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

/// The name to print for a sender the app is quieting.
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
/// with a date in it keeps both.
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

/// The flags a row carries, strongest first.
///
/// A sender can be more than one at once — muted *and* archived is the common
/// case for a shop you want quiet but not gone — so the row shows every flag it
/// has rather than collapsing to a single state.
List<String> flagsOf(Map<String, Object?> row) => <String>[
      if (((row['blocked'] as num?) ?? 0) == 1) 'blocked',
      if (((row['archived'] as num?) ?? 0) == 1) 'archived',
      if (((row['muted'] as num?) ?? 0) == 1) 'muted',
    ];

/// What a flag is called on screen.
String flagLabel(String flag, int count) {
  final String one = switch (flag) {
    'blocked' => 'blocked',
    'archived' => 'archived',
    'muted' => 'muted',
    _ => flag,
  };
  return count == 1 ? '1 $one' : '$count $one';
}

/// The verb that undoes a flag, in the same voice as the original action.
String undoLabel(String flag) => switch (flag) {
      'blocked' => 'Unblock',
      'muted' => 'Unmute',
      'archived' => 'Unarchive',
      _ => 'Undo',
    };

/// The line above the list: how many of each, or a sentence when there is nothing.
String sendersSummary(int blocked, int archived, int muted) {
  final List<String> parts = <String>[
    if (blocked > 0) flagLabel('blocked', blocked),
    if (archived > 0) flagLabel('archived', archived),
    if (muted > 0) flagLabel('muted', muted),
  ];
  if (parts.isEmpty) return 'Nobody is blocked, archived or muted.';
  return '${parts.join(' · ')} · each one can be undone below.';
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
    final List<Map<String, Object?>> rows = await widget.state.store.sendersWithFlags();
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

  Future<void> _undo(Map<String, Object?> row, String flag) async {
    final int id = ((row['id'] as num?) ?? 0).toInt();
    if (id == 0 || !_busy.add(id)) return;
    final String name = blockedSenderName(
      row,
      contactName: widget.state.contactNameFor('${row['address'] ?? ''}'),
    );
    final int count = ((row['message_count'] as num?) ?? 0).toInt();
    try {
      switch (flag) {
        case 'blocked':
          await widget.state.store.unblockThread(id);
        case 'muted':
          await widget.state.store.setThreadFlags(id, muted: false);
        case 'archived':
          await widget.state.store.setThreadFlags(id, archived: false);
      }
      if (!mounted) return;
      // Re-read rather than filtering the row out locally: a sender who was both
      // muted and archived still has something to show, and deleting their row
      // on the first undo would hide the second flag with it.
      await _load();
      if (!mounted) return;
      // Counts are read by the inbox, the tabs and this screen's own Settings
      // row; a stale number here is how "unblocked" looks like it did nothing.
      await widget.state.refreshCounts();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(flag == 'blocked'
              ? unblockedMessage(name, count)
              : '$name: ${undoLabel(flag).toLowerCase()}d'),
        ),
      );
    } finally {
      _busy.remove(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    int flagged(String f) =>
        _rows.where((Map<String, Object?> r) => flagsOf(r).contains(f)).length;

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
                      child: Text('Senders',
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
                  sendersSummary(flagged('blocked'), flagged('archived'), flagged('muted')),
                  style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : _rows.isEmpty
                        ? const EmptyState(
                            icon: Icons.shield_outlined,
                            title: 'Nothing hidden',
                            message: 'Block, mute or archive a sender and they are listed '
                                'here with one tap to undo it. Nothing the app quiets is '
                                'out of reach.',
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: _rows.length,
                            separatorBuilder: (BuildContext _, int _) =>
                                const SizedBox(height: 10),
                            itemBuilder: (BuildContext context, int i) {
                              final Map<String, Object?> row = _rows[i];
                              return _SenderFlagRow(
                                row: row,
                                skin: skin,
                                busy: _busy.contains(((row['id'] as num?) ?? 0).toInt()),
                                onUndo: (String flag) => _undo(row, flag),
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

/// One sender with every flag they carry, each flag with its own undo.
///
/// Per-flag buttons rather than one "restore everything": a sender can be muted
/// *and* archived, and the owner may want their alerts back without their mail
/// returning to the inbox.
class _SenderFlagRow extends StatelessWidget {
  const _SenderFlagRow({
    required this.row,
    required this.skin,
    required this.busy,
    required this.onUndo,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final bool busy;
  final void Function(String flag) onUndo;

  @override
  Widget build(BuildContext context) {
    final String address = '${row['address'] ?? ''}';
    final int count = ((row['message_count'] as num?) ?? 0).toInt();
    final List<String> flags = flagsOf(row);
    final bool blocked = flags.contains('blocked');
    // A blocked sender keeps the spam colour they were given, so the row reads as
    // "this is the spam one" at a glance; anything else takes its own category.
    final Color tint =
        skin.categoryColor(blocked ? 'spam' : '${row['category'] ?? 'personal'}');
    final String name = blockedSenderName(row);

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
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  // The count, then what the app is doing about them. A blocked
                  // row said only "4 messages", so the strongest state on this
                  // screen was the one the caption omitted — the red avatar was
                  // carrying the meaning on colour alone.
                  // blockedSenderCaption already leads with the count, so only
                  // the unblocked rows need it prefixed. The first version joined
                  // both and printed "4 messages · 4 messages · blocked on…".
                  blocked
                      ? blockedSenderCaption(row)
                      : <String>[
                          '$count ${count == 1 ? 'message' : 'messages'}',
                          flags
                              .map((String f) => flagLabel(f, 1).replaceFirst('1 ', ''))
                              .join(' · '),
                        ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.textFaint, size: 11),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          // A plain text button per flag, not an icon: the undo is the one action
          // here and it should not need discovering through a tooltip. The spoken
          // label names the sender, because a screen reader walking eight
          // identical "Unblock" buttons says nothing about which one it is on.
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              for (final String f in flags)
                Semantics(
                  button: true,
                  label: '${undoLabel(f)} $name',
                  excludeSemantics: true,
                  onTap: busy ? null : () => onUndo(f),
                  child: TextButton(
                    onPressed: busy ? null : () => onUndo(f),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(0, 32),
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: skin.accent,
                    ),
                    child: Text(
                      busy ? '…' : undoLabel(f),
                      style: Typo.body(skin.accent, size: 12, weight: FontWeight.w600),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
