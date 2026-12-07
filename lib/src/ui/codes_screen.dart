/// Codes: live one-time passwords, with a countdown that actually counts.
///
/// The previous build computed the remaining time once, at build, and never
/// rebuilt — so "8:42 left" was frozen until the user navigated away and back.
/// This screen owns a one-second ticker and cancels it on dispose.
library;

import 'dart:async';

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'shell.dart';

class CodesScreen extends StatefulWidget {
  const CodesScreen({super.key, required this.state});

  final AppState state;

  @override
  State<CodesScreen> createState() => _CodesScreenState();
}

class _CodesScreenState extends State<CodesScreen> {
  List<Map<String, Object?>> _codes = <Map<String, Object?>>[];
  bool _loading = true;
  Timer? _ticker;
  int _now = DateTime.now().millisecondsSinceEpoch;

  @override
  void initState() {
    super.initState();
    _load();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now().millisecondsSinceEpoch);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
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
    final List<Map<String, Object?>> rows = await widget.state.store.activeCodes(nowMs: _now);
    if (!mounted) return;
    setState(() {
      _codes = rows;
      _loading = false;
    });
  }

  Future<void> _copy(String code) async {
    await Clipboard.setData(ClipboardData(text: code));
    HapticFeedback.selectionClick();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Copied $code')));
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return PageFrame(
      child: Column(
        children: <Widget>[
          ScreenHeader(
            title: 'Codes',
            caption: _codes.isEmpty
                ? 'Nothing waiting to be typed'
                : '${_codes.length} live · they disappear when they expire',
            actions: <Widget>[
              RoundButton(
                icon: Icons.refresh_rounded,
                tooltip: 'Re-read messages',
                onPressed: () async {
                  await widget.state.syncInbox();
                  await _load();
                },
              ),
            ],
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                : _codes.isEmpty
                    ? EmptyState(
                        icon: Icons.password_rounded,
                        title: 'No live codes',
                        message:
                            'One-time passwords appear here with a countdown while they are still valid. Expired and used codes drop off by themselves.',
                        action: FilledButton.tonal(
                          onPressed: () async {
                            await widget.state.syncInbox();
                            await _load();
                          },
                          child: const Text('Check for new messages'),
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                        itemCount: _codes.length,
                        itemBuilder: (BuildContext context, int index) {
                          final Map<String, Object?> code = _codes[index];
                          return Stagger(
                            index: index,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: _CodeCard(
                                code: code,
                                now: _now,
                                skin: skin,
                                onCopy: () => _copy((code['code'] as String?) ?? ''),
                                onUsed: () async {
                                  await widget.state.store
                                      .markCodeUsed((code['id']! as num).toInt());
                                  await _load();
                                },
                              ),
                            ),
                          );
                        },
                      ),
          ),
        ],
      ),
    );
  }
}

class _CodeCard extends StatelessWidget {
  const _CodeCard({
    required this.code,
    required this.now,
    required this.skin,
    required this.onCopy,
    required this.onUsed,
  });

  final Map<String, Object?> code;
  final int now;
  final Skin skin;
  final VoidCallback onCopy;
  final VoidCallback onUsed;

  @override
  Widget build(BuildContext context) {
    final String value = (code['code'] as String?) ?? '';
    final String purpose = (code['purpose'] as String?) ?? 'otp';
    final String sender = (code['sender'] as String?) ?? '';
    final int? expiresAt = (code['expires_at'] as num?)?.toInt();
    final int remaining = expiresAt == null ? 0 : expiresAt - now;
    final bool expired = remaining <= 0;
    final double life = (remaining / (10 * 60 * 1000)).clamp(0.0, 1.0);
    final Color tint = expired
        ? skin.textFaint
        : (remaining < 90 * 1000 ? skin.warning : skin.accent);

    return Glass(
      radius: 18,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      glow: expired ? null : tint,
      borderColor: expired ? null : tint.withValues(alpha: 0.3),
      onTap: onCopy,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: tint.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(5),
                  border: Border.all(color: tint.withValues(alpha: 0.28)),
                ),
                child: Text(
                  purpose.toUpperCase(),
                  style: Typo.label(tint, size: 9),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  sender.isEmpty ? 'Unknown sender' : sender,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Typo.body(skin.textDim, size: 11.5),
                ),
              ),
              RingProgress(
                value: expired ? 0 : life,
                color: tint,
                size: 38,
                stroke: 3,
                child: Text(
                  expired ? '—' : countdown(remaining),
                  style: Typo.num(tint, size: 9, weight: FontWeight.w700, tracking: 0),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  value,
                  style: Typo.code(skin.text, size: 32, weight: FontWeight.w600),
                ),
              ),
              IconButton(
                onPressed: onCopy,
                icon: Icon(Icons.copy_rounded, size: 18, color: skin.textDim),
                tooltip: 'Copy',
              ),
            ],
          ),
          const SizedBox(height: 2),
          Row(
            children: <Widget>[
              Icon(Icons.schedule_rounded, size: 11, color: skin.textFaint),
              const SizedBox(width: 4),
              Text(
                expiresAt == null ? 'No expiry found' : 'Until ${clockTime(expiresAt)}',
                style: Typo.body(skin.textFaint, size: 11),
              ),
              const Spacer(),
              TextButton(
                onPressed: onUsed,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                ),
                child: Text('Mark used', style: Typo.body(skin.textDim, size: 11.5)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
