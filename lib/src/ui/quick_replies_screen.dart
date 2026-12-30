/// Manage the quick replies offered in a conversation, in compose and as smart
/// reply choices on a message notification.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'shell.dart';

class QuickRepliesScreen extends StatefulWidget {
  const QuickRepliesScreen({super.key, required this.state});
  final AppState state;

  @override
  State<QuickRepliesScreen> createState() => _QuickRepliesScreenState();
}

class _QuickRepliesScreenState extends State<QuickRepliesScreen> {
  late List<String> _items;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _items = List<String>.from(widget.state.quickReplies);
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    await widget.state.setQuickReplies(_items);
    if (!mounted) return;
    setState(() => _busy = false);
  }

  Future<void> _edit({int? index}) async {
    final TextEditingController c = TextEditingController(
      text: index == null ? '' : _items[index],
    );
    final String? result = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text(index == null ? 'Add quick reply' : 'Edit quick reply'),
        content: TextField(
          controller: c,
          autofocus: true,
          maxLength: 120,
          maxLines: 2,
          decoration: const InputDecoration(hintText: 'Type your quick reply'),
        ),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, c.text.trim()),
            child: Text(index == null ? 'Add' : 'Save'),
          ),
        ],
      ),
    );
    c.dispose();
    if (result == null || result.isEmpty) return;
    setState(() {
      if (index == null) {
        _items.add(result);
      } else {
        _items[index] = result;
      }
    });
    await _save();
  }

  Future<void> _delete(int index) async {
    final String removed = _items[index];
    setState(() => _items.removeAt(index));
    await _save();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Quick reply removed'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            if (!mounted) return;
            setState(() => _items.insert(index.clamp(0, _items.length), removed));
            await _save();
          },
        ),
      ),
    );
  }

  Future<void> _reset() async {
    final List<String> old = List<String>.from(_items);
    setState(() => _items = List<String>.from(AppState.defaultQuickReplies));
    await _save();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Restored the starter quick replies'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            setState(() => _items = old);
            await _save();
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 12, 4),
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
                        children: <Widget>[
                          Text('Quick replies',
                              style: Typo.title(skin.text, size: 18)),
                          Text('Tap one in a chat or reply from the shade',
                              style: Typo.body(skin.textFaint, size: 11.5)),
                        ],
                      ),
                    ),
                    TextButton(
                      onPressed: _busy ? null : _reset,
                      child: const Text('Reset'),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                  children: <Widget>[
                    for (int i = 0; i < _items.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Glass(
                          padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
                          child: Row(
                            children: <Widget>[
                              Expanded(
                                child: Text(
                                  _items[i],
                                  style: Typo.body(skin.text, size: 13, height: 1.4),
                                ),
                              ),
                              IconButton(
                                tooltip: 'Edit quick reply',
                                icon: Icon(Icons.edit_outlined,
                                    size: 17, color: skin.textDim),
                                onPressed: () => _edit(index: i),
                              ),
                              IconButton(
                                tooltip: 'Delete quick reply',
                                icon: Icon(Icons.close_rounded,
                                    size: 17, color: skin.textFaint),
                                onPressed: () => _delete(i),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(height: 6),
                    OutlinedButton.icon(
                      onPressed: () => _edit(),
                      icon: const Icon(Icons.add_rounded, size: 17),
                      label: const Text('Add quick reply'),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(double.infinity, 44),
                      ),
                    ),
                    if (_items.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 18),
                        child: Text(
                          'No quick replies yet. Add a few sentences you send often.',
                          textAlign: TextAlign.center,
                          style: Typo.body(skin.textFaint, size: 12),
                        ),
                      ),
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
