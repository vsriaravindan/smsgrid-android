/// One sender's conversation: every stored message from one address, both ways.
///
/// The inbox folds a run of messages from one number into a single line; this is
/// what that line opens. Oldest at the top and newest at the bottom, like every
/// chat the owner has used. Both sides appear, because the phone's sent folder is
/// read as well as the inbox: the owner's own words sit on the right, since a
/// one-sided conversation reads as the other person talking to themselves — and
/// worse, an owner's reply rendered on the left looks like something they never
/// said being said *to* them.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/money.dart' show firstRupeeAmount;
import 'compose_screen.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart';
import 'shell.dart';

/// How far back one conversation loads.
///
/// `messagesFromSender` applies its LIMIT to an oldest-first order, so a small
/// cap would keep the *old* end of a busy thread and drop the messages the user
/// opened it to read. 2,000 is far past any sender on a phone and still a
/// single cheap query.
const int kThreadLimit = 2000;

class SenderThreadScreen extends StatefulWidget {
  const SenderThreadScreen({
    super.key,
    required this.state,
    required this.address,
  });

  final AppState state;

  /// The raw sender address exactly as the inbox row carried it.
  ///
  /// Raw, not the prettified label: `messagesFromSender` matches on equality,
  /// so "HDFCBK" would find nothing when the row stores "VM-HDFCBK".
  final String address;

  @override
  State<SenderThreadScreen> createState() => _SenderThreadScreenState();
}

class _SenderThreadScreenState extends State<SenderThreadScreen> {
  final ScrollController _scroll = ScrollController();
  final TextEditingController _input = TextEditingController();

  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  bool _loading = true;
  bool _sending = false;
  String? _error;
  String? _sendError;

  @override
  void initState() {
    super.initState();
    _load(initial: true);
  }

  @override
  void dispose() {
    _scroll.dispose();
    _input.dispose();
    super.dispose();
  }

  /// Read the conversation. [initial] also lands the list on the newest message.
  ///
  /// The contact lookup is awaited before the first paint so the title does not
  /// flicker from the address to a saved name a frame later.
  Future<void> _load({bool initial = false}) async {
    try {
      final List<Map<String, Object?>> rows =
          await widget.state.store.messagesFromSender(widget.address, limit: kThreadLimit);
      await widget.state.resolveContactNames(<String>[widget.address]);
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _error = null;
        _loading = false;
      });
      if (initial) _jumpToBottom();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.toString();
        _loading = false;
      });
    }
  }

  /// Jump, never animate: opening a 200-message thread has to spend zero time
  /// scrolling past history to reach the message that prompted the tap.
  ///
  /// A lazy list only knows the extent of the children it has built, so the first
  /// jump can stop at an estimate. The follow-up jump, one frame later, lands on
  /// the true newest bubble once the tail has been laid out.
  void _jumpToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final double extent = _scroll.position.maxScrollExtent;
        if (_scroll.position.pixels >= extent - 1) return;
        _scroll.jumpTo(extent);
      });
    });
  }

  /// Open one message, marking it read on the way — the same contract the inbox
  /// row has, so the unread count drops when a bubble is actually looked at.
  Future<void> _open(Map<String, Object?> row) async {
    final int id = ((row['id'] as num?) ?? 0).toInt();
    await widget.state.store.markRead(id);
    unawaited(widget.state.dismissConversationNotification(widget.address));
    if (!mounted) return;
    setState(() {
      // The list owns its copies, so reflect the read state locally rather than
      // re-running the query the user is looking at.
      for (final Map<String, Object?> r in _rows) {
        if (((r['id'] as num?) ?? 0).toInt() == id) r['read'] = 1;
      }
    });
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MessageDetailScreen(
          state: widget.state,
          message: row,
        ),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _compose() async {
    final bool? sent = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => ComposeScreen(
          state: widget.state,
          initialTo: widget.address,
        ),
      ),
    );
    if (!mounted) return;
    if (sent == true) await _load(initial: true);
  }

  /// Send the draft in the conversation's own message box.
  Future<void> _sendInline() async {
    if (_sending || _input.text.trim().isEmpty) return;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    final String? failure = await sendSmsNow(
      state: widget.state,
      to: widget.address,
      body: _input.text,
    );
    if (!mounted) return;
    if (failure != null) {
      setState(() {
        _sending = false;
        _sendError = failure;
      });
      return;
    }
    _input.clear();
    setState(() {
      _sending = false;
      _sendError = null;
    });
    // Reload from the store and land on the outgoing bubble just appended.
    await _load(initial: true);
  }

  Widget _composer(Skin skin, String title) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Container(height: 1.4, decoration: const BoxDecoration(gradient: Neon.sweep)),
        Container(
          decoration: BoxDecoration(
            color: Color.alphaBlend(
              skin.surface.withValues(alpha: 0.94),
              skin.bg,
            ),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: Neon.cyan.withValues(alpha: 0.10),
                blurRadius: 14,
                spreadRadius: 0.5,
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 10, 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (_sendError != null)
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Text(
                        _sendError!,
                        style: Typo.body(Neon.red, size: 11.5, height: 1.3),
                      ),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _input,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _sendInline(),
                          style: Typo.body(skin.text, size: 14),
                          decoration: InputDecoration(
                            hintText: 'Message $title',
                            hintStyle: Typo.body(skin.textFaint, size: 13.5),
                            filled: true,
                            fillColor: skin.surface.withValues(alpha: 0.75),
                            isDense: true,
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 11),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(color: skin.line),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: BorderSide(
                                color: Neon.cyan.withValues(alpha: 0.28),
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(22),
                              borderSide: const BorderSide(
                                color: Neon.cyan,
                                width: 1.4,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _input,
                        builder: (BuildContext _, TextEditingValue value, Widget? _) {
                          final bool canSend =
                              value.text.trim().isNotEmpty && !_sending;
                          return IconButton(
                            key: const Key('thread-send'),
                            tooltip: 'Send message',
                            onPressed: canSend ? _sendInline : null,
                            style: IconButton.styleFrom(
                              backgroundColor: Neon.cyan,
                              foregroundColor: Neon.ink,
                              disabledBackgroundColor: skin.line,
                              disabledForegroundColor: skin.textFaint,
                              elevation: canSend ? 6 : 0,
                              shadowColor: Neon.cyan.withValues(alpha: 0.85),
                              side: canSend
                                  ? BorderSide(
                                      color: Colors.white.withValues(alpha: 0.5),
                                      width: 0.8,
                                    )
                                  : null,
                              minimumSize: const Size(46, 46),
                            ),
                            icon: _sending
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Neon.ink,
                                    ),
                                  )
                                : const Icon(Icons.send_rounded, size: 18),
                          );
                        },
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final String title = senderThreadTitle(
      widget.address,
      contactName: widget.state.contactNameFor(widget.address),
    );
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
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Typo.title(skin.text, size: 17),
                          ),
                          if (!_loading)
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                messageCountLabel(_rows.length),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Typo.body(skin.textDim, size: 11.5),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    RoundButton(
                      icon: Icons.edit_rounded,
                      tooltip: 'Compose to $title',
                      onPressed: _compose,
                    ),
                  ],
                ),
              ),
              Expanded(child: _body(skin, title)),
              _composer(skin, title),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(Skin skin, String title) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    if (_error != null) {
      return EmptyState(
        icon: Icons.error_outline_rounded,
        title: 'Could not load this conversation',
        message: _error!,
        action: FilledButton.tonal(
          onPressed: () {
            setState(() => _loading = true);
            _load(initial: true);
          },
          child: const Text('Retry'),
        ),
      );
    }
    if (_rows.isEmpty) {
      return EmptyState(
        icon: Icons.forum_outlined,
        title: 'No messages',
        message: 'Nothing from $title is stored on this phone. A sync will '
            'bring over anything the device still has.',
      );
    }
    return ListView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(14, 6, 14, 24),
      itemCount: _rows.length,
      itemBuilder: (BuildContext context, int index) {
        final Map<String, Object?> row = _rows[index];
        return SenderBubble(
          row: row,
          skin: skin,
          onTap: () => _open(row),
        );
      },
    );
  }
}

/// One message in a conversation, aligned by who wrote it.
///
/// Incoming on the left, the owner's own outgoing message on the right. Which
/// side is a fact about the phone's two folders, not a style choice: rendering an
/// owner's reply on the left makes it read as something the other person said to
/// them, which is a wrong app rather than an ugly one.
///
/// [onTap] opens the message detail; it is optional so the bubble can be mounted
/// on its own in a test.
@visibleForTesting
class SenderBubble extends StatelessWidget {
  const SenderBubble({
    super.key,
    required this.row,
    required this.skin,
    this.onTap,
  });

  final Map<String, Object?> row;
  final Skin skin;
  final VoidCallback? onTap;

  /// True when this row is the owner's own message.
  ///
  /// Anything that is not exactly `'out'` is incoming, because the direction
  /// column has a `'in'` default and older rows predate it: a missing or null
  /// value must render as an ordinary received message, never as something the
  /// owner wrote.
  static bool isOutbound(Map<String, Object?> row) =>
      (row['direction'] as String?) == 'out';

  @override
  Widget build(BuildContext context) {
    final bool outbound = isOutbound(row);
    final String category = (row['category'] as String?) ?? 'personal';
    final Color accent = skin.categoryColor(category);
    final String body = (row['body'] as String?) ?? '';
    final int receivedAt = (row['received_at'] as num?)?.toInt() ?? 0;
    final bool unread = ((row['read'] as num?)?.toInt() ?? 0) == 0;
    final double? amount = firstRupeeAmount(body);
    // A bubble may run to 84% of the window, capped so a desktop-width page does
    // not turn one SMS into a 1,000-character line.
    final double maxWidth = (MediaQuery.sizeOf(context).width * 0.84).clamp(220.0, 620.0);

    // Long-press or the copy icon copies the whole SMS. Opening the message
    // detail had copy, but this screen is where the owner reads a whole
    // conversation, and plain Text bubbles gave no way to copy one there.
    Future<void> copyMessage() async {
      final String text = body.trim();
      if (text.isEmpty) return;
      await Clipboard.setData(ClipboardData(text: text));
      if (!context.mounted) return;
      ScaffoldMessenger.maybeOf(context)
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(
            content: Text('Message copied'),
            duration: Duration(seconds: 2),
          ),
        );
    }

    // The owner's own bubble takes the palette's accent, incoming keeps the
    // neutral hairline (or its category colour when unread). Different hue, not
    // just different strength: the first version tinted this so quietly that the
    // bubble read as one more incoming alert, which is the bug this whole change
    // exists to fix. A soft accent glow carries the distinction at a glance
    // without inventing a colour.
    //
    // An outbound row is never "unread" — the owner wrote it — so the unread
    // emphasis is skipped outright rather than trusting the stored flag.
    final Color? border = outbound
        ? Neon.cyan.withValues(alpha: 0.58)
        : (unread ? accent.withValues(alpha: 0.32) : null);

    return Align(
      alignment: outbound ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Glass(
            radius: 16,
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            borderColor: border,
            glow: outbound ? Neon.cyan : null,
            onTap: onTap,
            onLongPress: copyMessage,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  body,
                  style: Typo.body(skin.text, size: 13.5, height: 1.5),
                ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    // No category chip on an outgoing message: the category is
                    // this app's guess about what a *sender* is telling the
                    // owner, and nobody classified the owner's own words.
                    if (outbound)
                      const Text(
                        'You',
                        style: TextStyle(
                          fontFamily: Typo.mono,
                          color: Neon.cyan,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.1,
                        ),
                      )
                    else
                      CategoryChip(category, dense: true),
                    if (amount != null) ...<Widget>[
                      const SizedBox(width: 6),
                      // The figure is whatever the extracted money helper sees
                      // first; no sign, because the bubble does not know whether
                      // the sender meant a debit or a credit.
                      Text(
                        money(amount),
                        style: Typo.num(skin.textDim, size: 12),
                      ),
                    ],
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        bubbleTimeLabel(receivedAt),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.right,
                        style: Typo.body(skin.textFaint, size: 10.5),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: 'Copy message',
                      onPressed: copyMessage,
                      icon: const Icon(Icons.copy_rounded, size: 14),
                      color: skin.textFaint,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 26,
                        minHeight: 26,
                      ),
                      visualDensity: VisualDensity.compact,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Pure helpers
//
// Kept at the top level, with no BuildContext, so the day arithmetic and the
// naming rules are unit-tested directly rather than only by eye.
// ---------------------------------------------------------------------------

/// The friendliest title a conversation can have.
///
/// A saved contact name wins; otherwise the raw address is shown exactly as it
/// arrived. The raw form is deliberate: it is what the owner would need in order
/// to copy, block or search for the sender, and the inbox's prettified label
/// ("HDFCBK" for "VM-HDFCBK") is a different string.
String senderThreadTitle(String address, {String? contactName}) {
  final String name = contactName?.trim() ?? '';
  if (name.isNotEmpty) return name;
  final String raw = address.trim();
  return raw.isEmpty ? 'Unknown sender' : raw;
}

/// `<N> messages`, the caption under the title.
String messageCountLabel(int count) =>
    '$count ${count == 1 ? 'message' : 'messages'}';

/// The stamp inside a bubble.
///
/// A list row can get away with "9:12 AM" because it sits in a day bucket; a
/// bubble cannot, because a conversation spans weeks and the clock alone would be
/// ambiguous. Today keeps just the time, yesterday and the rest of the week add
/// the day name, and anything older adds the date — all through [dayLabel] and
/// [clockTime], the same formatters the inbox already uses.
String bubbleTimeLabel(int epochMs, {int? nowMs}) {
  final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  final String day = dayLabel(epochMs, nowMs: now);
  if (day == 'Today') return clockTime(epochMs);
  return '$day, ${clockTime(epochMs)}';
}
