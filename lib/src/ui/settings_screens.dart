/// Rules and Settings — the two screens that explain and control the app.
library;

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/rules.dart';
import '../ui/theme.dart';
import '../ui/widgets.dart';

// ---------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------

class RulesScreen extends StatefulWidget {
  const RulesScreen({super.key, required this.state});
  final AppState state;

  @override
  State<RulesScreen> createState() => _RulesScreenState();
}

class _RulesScreenState extends State<RulesScreen> {
  List<UserRule> _userRules = <UserRule>[];
  final TextEditingController _pattern = TextEditingController();
  final TextEditingController _weight = TextEditingController(text: '9');
  String _kind = 'body';
  String _category = 'transaction';
  String _testSender = 'VM-HDFCBANK';
  String _testBody = 'Rs 1,250.00 debited from A/c XX4321. Avl Bal INR 12,345.67.';
  Classification? _testResult;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _pattern.dispose();
    _weight.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final List<UserRule> rules = await widget.state.store.userRules();
    if (!mounted) return;
    setState(() => _userRules = rules);
  }

  Future<void> _add() async {
    final String pattern = _pattern.text.trim();
    if (pattern.isEmpty) return;
    try {
      RegExp(pattern);
    } on FormatException {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('That is not a valid regular expression'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }
    await widget.state.store.addUserRule(UserRule(
      kind: _kind,
      pattern: pattern,
      category: _category,
      weight: double.tryParse(_weight.text.trim()),
    ));
    _pattern.clear();
    await _load();
  }

  void _test() {
    setState(() {
      _testResult = widget.state.engine.classify(
        _testSender,
        _testBody,
        userRules: _userRules,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final RulesEngine engine = widget.state.engine;
    final Map<String, int> byCategory = engine.shippedCountsByCategory;

    return Scaffold(
      appBar: AppBar(title: const Text('Rules')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: <Widget>[
          Text(
            'The classifier is a set of weighted patterns, not a black box. Your rules run first and win outright.',
            style: TextStyle(
              fontSize: 13,
              height: 1.45,
              color: Theme.of(context).brightness == Brightness.dark
                  ? Colors.white54
                  : const Color(0xFF5C6270),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(child: _Stat(value: '${engine.senderRuleCount}', label: 'sender')),
              const SizedBox(width: 8),
              Expanded(child: _Stat(value: '${engine.bodyRuleCount}', label: 'body')),
              const SizedBox(width: 8),
              Expanded(child: _Stat(value: '${engine.negationCount}', label: 'negation')),
              const SizedBox(width: 8),
              Expanded(child: _Stat(value: '${_userRules.length}', label: 'yours')),
            ],
          ),
          const SizedBox(height: 18),
          const _SectionTitle('Add a rule'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: _kind,
                          decoration: const InputDecoration(labelText: 'Match on'),
                          items: const <DropdownMenuItem<String>>[
                            DropdownMenuItem(value: 'body', child: Text('Message body')),
                            DropdownMenuItem(value: 'sender', child: Text('Sender address')),
                          ],
                          onChanged: (String? v) => setState(() => _kind = v ?? 'body'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: DropdownButtonFormField<String>(
                          initialValue: _category,
                          decoration: const InputDecoration(labelText: 'Category'),
                          items: <DropdownMenuItem<String>>[
                            for (final String c in kCategories)
                              DropdownMenuItem(value: c, child: Text(categoryLabel(c))),
                          ],
                          onChanged: (String? v) =>
                              setState(() => _category = v ?? 'transaction'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _pattern,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                    decoration: const InputDecoration(
                      labelText: 'Pattern (regular expression)',
                      hintText: r'^AD-MYNTRA$',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: <Widget>[
                      SizedBox(
                        width: 110,
                        child: TextField(
                          controller: _weight,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(labelText: 'Weight'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton(
                          onPressed: _add,
                          child: const Text('Add rule'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          if (_userRules.isNotEmpty) ...<Widget>[
            const SizedBox(height: 18),
            const _SectionTitle('Your rules'),
            Card(
              child: Column(
                children: <Widget>[
                  for (int i = 0; i < _userRules.length; i++) ...<Widget>[
                    if (i > 0) const Divider(height: 1),
                    ListTile(
                      dense: true,
                      leading: Icon(
                        _userRules[i].kind == 'sender'
                            ? Icons.alternate_email
                            : Icons.text_fields,
                        size: 18,
                      ),
                      title: Text(
                        _userRules[i].pattern,
                        style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                      ),
                      subtitle: Text(
                        '${categoryLabel(_userRules[i].category)} · weight ${_userRules[i].weight ?? 9}',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      trailing: IconButton(
                        icon: const Icon(Icons.delete_outline, size: 18),
                        onPressed: () async {
                          final int? id = await _ruleId(_userRules[i]);
                          if (id != null) {
                            await widget.state.store.deleteUserRule(id);
                            await _load();
                          }
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          const SizedBox(height: 18),
          const _SectionTitle('Test the classifier'),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: <Widget>[
                  TextField(
                    controller: TextEditingController(text: _testSender),
                    decoration: const InputDecoration(labelText: 'Sender'),
                    onChanged: (String v) => _testSender = v,
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: TextEditingController(text: _testBody),
                    decoration: const InputDecoration(labelText: 'Message'),
                    maxLines: 3,
                    onChanged: (String v) => _testBody = v,
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton(onPressed: _test, child: const Text('Classify')),
                  ),
                  if (_testResult != null) ...<Widget>[
                    const SizedBox(height: 12),
                    Row(
                      children: <Widget>[
                        CategoryChip(_testResult!.category),
                        const SizedBox(width: 8),
                        Text(
                          '${(_testResult!.confidence * 100).round()}% confident',
                          style: const TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        _testResult!.reason,
                        style: const TextStyle(fontSize: 12, height: 1.4),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 18),
          const _SectionTitle('Shipped patterns'),
          Text(
            '${engine.senderRuleCount} sender and ${engine.bodyRuleCount} body patterns across '
            '${byCategory.length} categories. Read-only; they ship with the app.',
            style: TextStyle(
              fontSize: 12,
              height: 1.45,
              color: Theme.of(context).brightness == Brightness.dark
                  ? Colors.white38
                  : Colors.black38,
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Future<int?> _ruleId(UserRule rule) async {
    final List<Map<String, Object?>> rows = await widget.state.store.db.query(
      'user_rules',
      columns: <String>['id'],
      where: 'pattern = ? AND category = ?',
      whereArgs: <Object?>[rule.pattern, rule.category],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['id'] as int?;
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.value, required this.label});
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Column(
          children: <Widget>[
            Text(
              value,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
            ),
            Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                color: Theme.of(context).brightness == Brightness.dark
                    ? Colors.white38
                    : Colors.black38,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Settings
// ---------------------------------------------------------------------------

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    required this.state,
    required this.onThemeChanged,
    required this.isDark,
  });

  final AppState state;
  final ValueChanged<bool> onThemeChanged;
  final bool isDark;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  @override
  Widget build(BuildContext context) {
    final AppState s = widget.state;
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(14),
        children: <Widget>[
          const _SectionTitle('Your data'),
          Card(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.sms_outlined),
                  title: const Text('Device messages'),
                  subtitle: Text('${s.localCount} on this phone, sorted locally'),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.cloud_off_outlined),
                  title: const Text('Nothing leaves this phone'),
                  subtitle: const Text(
                    'No account, no server, no telemetry. Messages are read, sorted and stored in local SQLite.',
                  ),
                  isThreeLine: true,
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          const _SectionTitle('Sync'),
          Card(
            child: Column(
              children: <Widget>[
                ListTile(
                  leading: const Icon(Icons.download_rounded),
                  title: const Text('Import from device inbox'),
                  subtitle: const Text('Read every SMS on this phone and sort it'),
                  trailing: s.busy
                      ? const SizedBox(
                          width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                      : null,
                  onTap: s.busy
                      ? null
                      : () async {
                          await s.syncInbox(full: true);
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('Imported ${s.lastImported} new message(s)'),
                              behavior: SnackBarBehavior.floating,
                            ),
                          );
                        },
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.replay_rounded),
                  title: const Text('Load the demo inbox'),
                  subtitle: const Text('86 sample messages, so you can see the sorting without sharing SMS'),
                  onTap: () async {
                    await s.loadDemoMessages();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Demo inbox loaded'),
                        behavior: SnackBarBehavior.floating,
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          const _SectionTitle('Appearance'),
          Card(
            child: Column(
              children: <Widget>[
                SwitchListTile(
                  secondary: const Icon(Icons.dark_mode_outlined),
                  title: const Text('Dark theme'),
                  value: widget.isDark,
                  onChanged: widget.onThemeChanged,
                ),
              ],
            ),
          ),
          const SizedBox(height: 18),
          const _SectionTitle('Data'),
          Card(
            child: ListTile(
              leading: const Icon(Icons.delete_forever_outlined, color: Color(0xFFE05252)),
              title: const Text('Erase everything'),
              subtitle: const Text('Removes every imported message and parsed entity from this phone'),
              onTap: () async {
                final bool? ok = await showDialog<bool>(
                  context: context,
                  builder: (BuildContext ctx) => AlertDialog(
                    title: const Text('Erase everything?'),
                    content: const Text(
                      'This deletes the local copy. Your messages stay in the phone\'s own SMS app — SMSGrid only ever reads them.',
                    ),
                    actions: <Widget>[
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('Cancel')),
                      FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('Erase')),
                    ],
                  ),
                );
                if (ok == true) {
                  await s.store.clearAll();
                  await s.refresh();
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Local data erased'),
                      behavior: SnackBarBehavior.floating,
                    ),
                  );
                }
              },
            ),
          ),
          const SizedBox(height: 18),
          const _SectionTitle('About'),
          Card(
            child: ListTile(
              leading: const Icon(Icons.info_outline),
              title: const Text('SMSGrid 1.0.0'),
              subtitle: const Text(
                'An open-source rebuild of Microsoft SMS Organizer, which retires on 17 January 2027. '
                'MIT licensed.',
              ),
              isThreeLine: true,
            ),
          ),
          const SizedBox(height: 24),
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
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
      ),
    );
  }
}
