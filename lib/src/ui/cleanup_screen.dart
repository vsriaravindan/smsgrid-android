/// Opt-in local cleanup: hide old OTPs, old promotions or blocked messages from
/// SMSGrid's own database. Never touches the phone's SMS provider, never runs
/// automatically, and every action can be undone.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'shell.dart';

class CleanupScreen extends StatefulWidget {
  const CleanupScreen({super.key, required this.state});
  final AppState state;

  @override
  State<CleanupScreen> createState() => _CleanupScreenState();
}

class _CleanupScreenState extends State<CleanupScreen> {
  bool _loading = true;
  List<int> _oldOtp = <int>[];
  List<int> _oldPromo = <int>[];
  List<int> _blocked = <int>[];
  int _hidden = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<int> otp = await widget.state.store.oldOtpMessageIds(
      olderThanMs: now - 7 * 86400000,
      nowMs: now,
    );
    final List<int> promo = await widget.state.store.oldPromotionMessageIds(
      olderThanMs: now - 30 * 86400000,
    );
    final List<int> blocked = await widget.state.store.blockedMessageIds();
    final int hidden = await widget.state.store.hiddenMessageCount();
    if (!mounted) return;
    setState(() {
      _oldOtp = otp;
      _oldPromo = promo;
      _blocked = blocked;
      _hidden = hidden;
      _loading = false;
    });
  }

  Future<void> _hideGroup(String title, String body, List<int> ids) async {
    if (ids.isEmpty) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: <Widget>[
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Hide')),
        ],
      ),
    );
    if (ok != true) return;
    await widget.state.store.deleteMany(ids);
    await widget.state.refreshCounts();
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Hid ${ids.length} ${ids.length == 1 ? 'message' : 'messages'} here'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            await widget.state.store.restoreMessages(ids);
            await widget.state.onDataReplaced();
            await _load();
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
                padding: const EdgeInsets.fromLTRB(10, 8, 16, 6),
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
                          Text('Storage & cleanup',
                              style: Typo.title(skin.text, size: 18)),
                          Text('Only hides local copies — never deletes from your SMS app',
                              style: Typo.body(skin.textFaint, size: 11.5)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : ListView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
                        children: <Widget>[
                          Text(
                            'Nothing is removed automatically. These actions only hide rows inside SMSGrid; the SMS provider on your phone is untouched, and every hide shows Undo.',
                            style: Typo.body(skin.textDim, size: 12, height: 1.5),
                          ),
                          const SizedBox(height: 16),
                          _CleanupCard(
                            icon: Icons.password_rounded,
                            title: 'Old OTP messages',
                            subtitle: '${_oldOtp.length} older than 7 days with an expired code',
                            button: 'Hide old OTPs',
                            enabled: _oldOtp.isNotEmpty,
                            skin: skin,
                            onTap: () => _hideGroup(
                              'Hide old OTP messages?',
                              'They disappear from SMSGrid only — your phone keeps its SMS copy, and Undo restores them here.',
                              _oldOtp,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _CleanupCard(
                            icon: Icons.local_offer_outlined,
                            title: 'Old promotions',
                            subtitle: '${_oldPromo.length} promotional messages older than 30 days',
                            button: 'Hide old promotions',
                            enabled: _oldPromo.isNotEmpty,
                            skin: skin,
                            onTap: () => _hideGroup(
                              'Hide old promotional messages?',
                              'Only SMSGrid hides them; the phone copy stays.',
                              _oldPromo,
                            ),
                          ),
                          const SizedBox(height: 10),
                          _CleanupCard(
                            icon: Icons.block_rounded,
                            title: 'Blocked messages',
                            subtitle: '${_blocked.length} messages from blocked senders',
                            button: 'Hide blocked messages',
                            enabled: _blocked.isNotEmpty,
                            skin: skin,
                            onTap: () => _hideGroup(
                              'Hide blocked messages?',
                              'They leave SMSGrid; unblocking a sender later still restores their future messages.',
                              _blocked,
                            ),
                          ),
                          const SizedBox(height: 18),
                          Text(
                            '$_hidden hidden ${_hidden == 1 ? 'message' : 'messages'} in SMSGrid right now.',
                            textAlign: TextAlign.center,
                            style: Typo.body(skin.textFaint, size: 11),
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

class _CleanupCard extends StatelessWidget {
  const _CleanupCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.button,
    required this.enabled,
    required this.skin,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String button;
  final bool enabled;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Glass(
      padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
      child: Row(
        children: <Widget>[
          Icon(icon, size: 19, color: skin.textDim),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title, style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600)),
                const SizedBox(height: 2),
                Text(subtitle, style: Typo.body(skin.textFaint, size: 11.5, height: 1.35)),
              ],
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: enabled ? onTap : null,
            child: Text(button, style: const TextStyle(fontSize: 11.5)),
          ),
        ],
      ),
    );
  }
}
