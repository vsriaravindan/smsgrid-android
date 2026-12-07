/// Inbox: category-filtered message list with search, plus the conversation view.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/rules.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';

class InboxScreen extends StatefulWidget {
  const InboxScreen({
    super.key,
    required this.state,
    required this.category,
    required this.onRefresh,
  });

  final AppState state;
  final String category;
  final Future<void> Function() onRefresh;

  @override
  State<InboxScreen> createState() => _InboxScreenState();
}

class _InboxScreenState extends State<InboxScreen> {
  List<Map<String, Object?>> _messages = <Map<String, Object?>>[];
  Map<String, int> _counts = <String, int>{};
  bool _loading = true;
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(InboxScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.category != widget.category) _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final List<Map<String, Object?>> rows = await widget.state.store.messages(
        category: widget.category == 'starred' ? null : widget.category,
        starred: widget.category == 'starred' ? true : null,
        search: _query.isEmpty ? null : _query,
      );
      final Map<String, int> counts = await widget.state.store.countsByCategory();
      if (!mounted) return;
      setState(() {
        _messages = rows;
        _counts = counts;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _open(Map<String, Object?> message) async {
    await widget.state.store.markRead(message['id']! as int);
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => MessageDetailScreen(
        state: widget.state,
        message: message,
        onChanged: _load,
      ),
    ));
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.category == 'all'
            ? 'SMSGrid'
            : widget.category == 'starred'
                ? 'Starred'
                : widget.category[0].toUpperCase() + widget.category.substring(1)),
        actions: <Widget>[
          IconButton(
            tooltip: 'Sync device inbox',
            icon: const Icon(Icons.sync),
            onPressed: () async {
              await widget.onRefresh();
              await _load();
            },
          ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(104),
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: TextField(
                  controller: _search,
                  decoration: InputDecoration(
                    hintText: 'Search messages, senders, amounts',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close, size: 18),
                            onPressed: () {
                              _search.clear();
                              setState(() => _query = '');
                              _load();
                            },
                          ),
                  ),
                  onChanged: (String value) {
                    setState(() => _query = value);
                    _load();
                  },
                ),
              ),
              SizedBox(
                height: 36,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  children: <Widget>[
                    for (final String category in <String>[...kCategories, 'starred'])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: _FilterChip(
                          label: category == 'starred'
                              ? 'Starred'
                              : category == 'all'
                                  ? 'All'
                                  : categoryLabel(category),
                          count: _counts[category] ?? 0,
                          selected: widget.category == category,
                          color: category == 'starred' || category == 'all'
                              ? kAccent
                              : categoryColor(category),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ],
          ),
        ),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _messages.isEmpty
              ? EmptyState(
                  icon: Icons.inbox_outlined,
                  title: _query.isEmpty ? 'No messages yet' : 'Nothing matches',
                  message: _query.isEmpty
                      ? 'Grant SMS permission and tap sync, or load the demo inbox from Settings to see how sorting works.'
                      : 'Try a different word, a sender, or an amount.',
                )
              : RefreshIndicator(
                  onRefresh: () async {
                    await widget.onRefresh();
                    await _load();
                  },
                  child: ListView.separated(
                    itemCount: _messages.length,
                    separatorBuilder: (_, __) => const Divider(indent: 68),
                    itemBuilder: (BuildContext context, int index) {
                      final Map<String, Object?> m = _messages[index];
                      return _MessageRow(
                        message: m,
                        onTap: () => _open(m),
                      );
                    },
                  ),
                ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.count,
    required this.selected,
    required this.color,
  });

  final String label;
  final int count;
  final bool selected;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: selected
            ? color.withValues(alpha: 0.14)
            : (dark ? const Color(0xFF1B2028) : Colors.white),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: selected ? color : (dark ? const Color(0xFF2A3038) : const Color(0xFFE2E5EB)),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: selected ? color : (dark ? Colors.white70 : const Color(0xFF4A4F59)),
            ),
          ),
          if (count > 0) ...<Widget>[
            const SizedBox(width: 5),
            Text(
              '$count',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: (selected ? color : (dark ? Colors.white38 : Colors.black38)),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow({required this.message, required this.onTap});

  final Map<String, Object?> message;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final String category = (message['category'] as String?) ?? 'personal';
    final String sender = (message['sender'] as String?) ?? '';
    final String body = (message['body'] as String?) ?? '';
    final int receivedAt = (message['received_at'] as int?) ?? 0;
    final bool unread = (message['read'] as int? ?? 0) == 0;
    final bool starred = (message['starred'] as int? ?? 0) == 1;

    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 11, 16, 11),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SenderAvatar(address: sender, category: category),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          senderLabel(sender),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: unread ? FontWeight.w700 : FontWeight.w600,
                          ),
                        ),
                      ),
                      if (starred)
                        const Padding(
                          padding: EdgeInsets.only(right: 4),
                          child: Icon(Icons.star, size: 13, color: Color(0xFFE0A72F)),
                        ),
                      Text(
                        dayLabel(receivedAt),
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Theme.of(context).brightness == Brightness.dark
                              ? Colors.white38
                              : Colors.black38,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    body,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white60
                          : const Color(0xFF5C6270),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: <Widget>[
                      CategoryChip(category, dense: true),
                      if (unread) ...<Widget>[
                        const SizedBox(width: 6),
                        Container(
                          width: 6,
                          height: 6,
                          decoration: const BoxDecoration(
                            color: kAccent,
                            shape: BoxShape.circle,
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
    );
  }
}

/// One message, with the classification explained and the entities surfaced.
class MessageDetailScreen extends StatefulWidget {
  const MessageDetailScreen({
    super.key,
    required this.state,
    required this.message,
    required this.onChanged,
  });

  final AppState state;
  final Map<String, Object?> message;
  final Future<void> Function() onChanged;

  @override
  State<MessageDetailScreen> createState() => _MessageDetailScreenState();
}

class _MessageDetailScreenState extends State<MessageDetailScreen> {
  late Map<String, Object?> _message;

  @override
  void initState() {
    super.initState();
    _message = Map<String, Object?>.from(widget.message);
  }

  Future<void> _correct(String category) async {
    final int threadId = _message['thread_id']! as int;
    await widget.state.store.correctThread(threadId, category);
    setState(() {
      _message['category'] = category;
      _message['confidence'] = 1.0;
    });
    await widget.onChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Moved to ${categoryLabel(category)} and learned a rule for this sender'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String category = (_message['category'] as String?) ?? 'personal';
    final String sender = (_message['sender'] as String?) ?? '';
    final String body = (_message['body'] as String?) ?? '';
    final int receivedAt = (_message['received_at'] as int?) ?? 0;
    final double confidence = ((_message['confidence'] as num?) ?? 0).toDouble();
    final bool starred = (_message['starred'] as int? ?? 0) == 1;

    final Classification explanation =
        widget.state.engine.classify(sender, body);

    return Scaffold(
      appBar: AppBar(
        title: Text(senderLabel(sender)),
        actions: <Widget>[
          IconButton(
            tooltip: starred ? 'Unstar' : 'Star',
            icon: Icon(starred ? Icons.star : Icons.star_border,
                color: starred ? const Color(0xFFE0A72F) : null),
            onPressed: () async {
              await widget.state.store.setStarred(_message['id']! as int, !starred);
              setState(() => _message['starred'] = starred ? 0 : 1);
            },
          ),
          IconButton(
            tooltip: 'Copy message',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: body));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Copied'), behavior: SnackBarBehavior.floating),
              );
            },
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: <Widget>[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      CategoryChip(category),
                      const Spacer(),
                      Text(
                        absoluteTime(receivedAt),
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).brightness == Brightness.dark
                              ? Colors.white38
                              : Colors.black38,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  SelectableText(
                    body,
                    style: const TextStyle(fontSize: 15, height: 1.5),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '${(confidence * 100).round()}% confident',
                    style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white38
                          : Colors.black38,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          _SectionTitle('Why it was sorted here'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    explanation.reason,
                    style: const TextStyle(fontSize: 13.5, height: 1.45),
                  ),
                  if (explanation.evidence.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 10),
                    for (final Evidence e in explanation.evidence.take(5))
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                              margin: const EdgeInsets.only(top: 2, right: 8),
                              decoration: BoxDecoration(
                                color: categoryColor(e.category).withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(4),
                              ),
                              child: Text(
                                e.kind,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: categoryColor(e.category),
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                '${e.match}  (${e.weight > 0 ? '+' : ''}${e.weight})',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontFamily: 'monospace',
                                  color: Theme.of(context).brightness == Brightness.dark
                                      ? Colors.white54
                                      : const Color(0xFF5C6270),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          _SectionTitle('Move this conversation'),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final String c in kCategories)
                ActionChip(
                  label: Text(categoryLabel(c)),
                  avatar: Icon(Icons.circle, size: 10, color: categoryColor(c)),
                  onPressed: c == category ? null : () => _correct(c),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8, left: 2),
      child: Text(
        text,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.1),
      ),
    );
  }
}
