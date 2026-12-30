/// Messages the owner queued to send later, with a one-tap cancel.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'design.dart';
import 'format.dart';
import 'shell.dart';

class ScheduledSmsScreen extends StatefulWidget {
  const ScheduledSmsScreen({super.key, required this.state});
  final AppState state;

  @override
  State<ScheduledSmsScreen> createState() => _ScheduledSmsScreenState();
}

class _ScheduledSmsScreenState extends State<ScheduledSmsScreen> {
  List<Map<String, Object?>> _rows = <Map<String, Object?>>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows =
        await widget.state.store.scheduledSms(pendingOnly: true);
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _loading = false;
    });
  }

  Future<void> _cancel(Map<String, Object?> row) async {
    final int id = ((row['id'] as num?) ?? 0).toInt();
    await widget.state.store.cancelScheduledSms(id);
    await widget.state.bridge.cancelScheduledSms(id);
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Scheduled message cancelled')),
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
                          Text('Scheduled messages',
                              style: Typo.title(skin.text, size: 18)),
                          Text('Send later, even with the app closed',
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
                    : _rows.isEmpty
                        ? const EmptyState(
                            icon: Icons.schedule_send_outlined,
                            title: 'Nothing scheduled',
                            message: 'In Compose, tap the clock icon to choose a date and time. The message is sent by an alarm.',
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 6, 16, 28),
                            itemCount: _rows.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 10),
                            itemBuilder: (BuildContext context, int i) {
                              final Map<String, Object?> row = _rows[i];
                              final int at = ((row['send_at'] as num?) ?? 0).toInt();
                              return Glass(
                                padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
                                child: Row(
                                  children: <Widget>[
                                    Icon(Icons.schedule_send_rounded,
                                        size: 18, color: skin.accent),
                                    const SizedBox(width: 10),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: <Widget>[
                                          Text(
                                            '${row['to_address'] ?? ''}',
                                            style: Typo.body(skin.text,
                                                size: 13.5, weight: FontWeight.w600),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '${row['body'] ?? ''}',
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: Typo.body(skin.textDim, size: 12, height: 1.35),
                                          ),
                                          const SizedBox(height: 4),
                                          Text(
                                            'Sends ${absoluteTime(at)}',
                                            style: Typo.body(skin.accent, size: 11,
                                                weight: FontWeight.w600),
                                          ),
                                        ],
                                      ),
                                    ),
                                    TextButton(
                                      onPressed: () => _cancel(row),
                                      child: const Text('Cancel'),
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
