/// Export and import SMS messages as portable files.
///
/// The encrypted `.sgrid` backup restores the whole database on this app; this
/// screen is the human-facing message export: every SMS as JSON (restorable) or
/// CSV (spreadsheet), importable into another SMSGrid install, plus the common
/// SMS Backup & Restore XML format. Nothing is written until an import preview
/// has been shown and confirmed.
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../app_state.dart';
import '../data/sms_export.dart';
import '../data/store.dart';
import 'backup_screen.dart' show BackupReader, BackupWriter;
import 'design.dart';
import 'shell.dart';

class MessagesExportScreen extends StatefulWidget {
  const MessagesExportScreen({
    super.key,
    required this.state,
    this.writer,
    this.reader,
  });

  final AppState state;

  /// The platform file-picker seam, injected for tests exactly as on BackupScreen.
  final BackupWriter? writer;
  final BackupReader? reader;

  @override
  State<MessagesExportScreen> createState() => _MessagesExportScreenState();
}

class _MessagesExportScreenState extends State<MessagesExportScreen> {
  int _messageCount = 0;
  bool _loading = true;
  bool _busy = false;
  String _busyLabel = '';
  String? _error;
  String? _done;

  SmsImportBundle? _bundle;
  SmsImportPreview? _preview;
  String? _previewName;

  @override
  void initState() {
    super.initState();
    _loadCount();
  }

  Future<void> _loadCount() async {
    try {
      final List<ExportedSms> all =
          await widget.state.store.exportMessages();
      if (!mounted) return;
      setState(() {
        _messageCount = all.length;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Could not read the message store.';
      });
    }
  }

  String _stamp() {
    final DateTime d = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year}${two(d.month)}${two(d.day)}';
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes bytes';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _export({required bool json}) async {
    final BackupWriter? writer = widget.writer;
    if (writer == null) {
      setState(() {
        _error = 'Saving a file needs the system file picker, which this build '
            'does not have. Nothing was written.';
        _done = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _busyLabel = 'Reading your messages…';
      _error = null;
      _done = null;
    });
    try {
      final List<ExportedSms> messages =
          await widget.state.store.exportMessages();
      if (messages.isEmpty) {
        setState(() {
          _error = 'There are no messages to export yet.';
        });
        return;
      }
      _busyLabel = 'Building the ${json ? 'JSON' : 'CSV'} file…';
      setState(() {});
      final String text =
          json ? encodeSmsJson(messages) : encodeSmsCsv(messages);
      final Uint8List bytes = Uint8List.fromList(utf8.encode(text));
      final String name =
          'smsgrid-messages-${_stamp()}.${json ? 'json' : 'csv'}';
      _busyLabel = 'Writing the file…';
      setState(() {});
      final String? saved = await writer(name, bytes);
      if (!mounted) return;
      setState(() {
        _done = saved == null
            ? 'Cancelled. Nothing was written.'
            : 'Saved $saved — ${messages.length} ${messages.length == 1 ? 'message' : 'messages'} '
                '(${_size(bytes.length)}).';
        _error = null;
      });
    } on PlatformException catch (e) {
      if (!mounted) return;
      final String? m = e.message;
      setState(() {
        _error = (m != null && m.trim().isNotEmpty)
            ? m
            : 'Could not write the file. Nothing was saved.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not write the file. Nothing was saved.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickImport() async {
    final BackupReader? reader = widget.reader;
    if (reader == null) {
      setState(() {
        _error = 'Opening a file needs the system file picker, which this build '
            'does not have. Nothing was changed.';
        _done = null;
      });
      return;
    }
    setState(() {
      _busy = true;
      _busyLabel = 'Reading the file…';
      _error = null;
      _done = null;
      _preview = null;
      _bundle = null;
      _previewName = null;
    });
    try {
      final ({String name, Uint8List bytes})? picked = await reader();
      if (!mounted) return;
      if (picked == null) {
        setState(() => _done = 'Cancelled. Nothing was read.');
        return;
      }
      final String text;
      try {
        text = utf8.decode(picked.bytes);
      } on FormatException {
        setState(() => _error =
            'That file is not readable text. Choose an SMSGrid JSON/CSV or an '
            'SMS Backup & Restore XML file.');
        return;
      }
      _busyLabel = 'Checking the file…';
      setState(() {});
      final SmsImportBundle bundle = parseSmsImport(text);
      if (bundle.messages.isEmpty) {
        setState(() {
          _error = 'No SMS messages were found in that file.';
        });
        return;
      }
      final SmsImportPreview preview =
          await widget.state.store.previewSmsImport(bundle.messages);
      if (!mounted) return;
      setState(() {
        _bundle = bundle;
        _preview = preview;
        _previewName = picked.name;
      });
    } on SmsExportFormatException catch (e) {
      if (!mounted) return;
      setState(() => _error = e.message);
    } on PlatformException catch (e) {
      if (!mounted) return;
      final String? m = e.message;
      setState(() {
        _error = (m != null && m.trim().isNotEmpty)
            ? m
            : 'Could not open that file. Nothing was changed.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not open that file. Nothing was changed.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmImport() async {
    final SmsImportBundle? bundle = _bundle;
    final SmsImportPreview? preview = _preview;
    if (bundle == null || preview == null || preview.fresh == 0) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Importing ${preview.fresh} messages…';
      _error = null;
      _done = null;
    });
    try {
      final SmsImportResult result = await widget.state.store.importMessages(
        bundle.messages,
        engine: widget.state.engine,
      );
      await widget.state.onMessagesImported();
      if (!mounted) return;
      final List<String> added = <String>[
        if (result.transactionsAdded > 0)
          '${result.transactionsAdded} ${result.transactionsAdded == 1 ? 'transaction' : 'transactions'}',
        if (result.remindersAdded > 0)
          '${result.remindersAdded} ${result.remindersAdded == 1 ? 'reminder' : 'reminders'}',
        if (result.codesAdded > 0)
          '${result.codesAdded} ${result.codesAdded == 1 ? 'code' : 'codes'}',
      ];
      setState(() {
        _preview = null;
        _bundle = null;
        _previewName = null;
        _done = 'Imported ${result.imported} '
            '${result.imported == 1 ? 'message' : 'messages'}'
            '${result.skipped > 0 ? ' · ${result.skipped} already in SMSGrid' : ''}'
            '${added.isEmpty ? '' : ' · rebuilt ${added.join(', ')}'}.';
        if (result.failed > 0) {
          _error = '${result.failed} ${result.failed == 1 ? 'message' : 'messages'} '
              'could not be imported.';
        }
      });
      await _loadCount();
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not import that file. Nothing was changed.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _rangeLabel(int? a, int? b) {
    if (a == null || b == null) return '—';
    String fmt(int ms) {
      final DateTime d = DateTime.fromMillisecondsSinceEpoch(ms);
      const List<String> months = <String>[
        'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
        'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
      ];
      return '${d.day} ${months[d.month - 1]} ${d.year}';
    }

    return a == b || fmt(a) == fmt(b) ? fmt(a) : '${fmt(a)} – ${fmt(b)}';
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
                      child: Text(
                        'Export & import messages',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Typo.title(skin.text, size: 17),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                  children: <Widget>[
                    Text(
                      'Your messages stay on this phone until you choose a file. '
                      'Exports include the SMS inbox and sent folder, not MMS.',
                      style: Typo.body(skin.textDim, size: 12, height: 1.5),
                    ),
                    if (_busy) ...<Widget>[
                      const SizedBox(height: 10),
                      Row(
                        children: <Widget>[
                          SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: skin.accent,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _busyLabel,
                              style: Typo.body(skin.textDim, size: 11.5),
                            ),
                          ),
                        ],
                      ),
                    ],
                    if (_done != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Glass(
                        padding: const EdgeInsets.all(12),
                        borderColor: skin.positive.withValues(alpha: 0.35),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(Icons.check_circle_rounded,
                                size: 16, color: skin.positive),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(_done!,
                                  style: Typo.body(skin.textDim,
                                      size: 12, height: 1.45)),
                            ),
                          ],
                        ),
                      ),
                    ],
                    if (_error != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Glass(
                        padding: const EdgeInsets.all(12),
                        borderColor: skin.danger.withValues(alpha: 0.4),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Icon(Icons.error_outline_rounded,
                                size: 16, color: skin.danger),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(_error!,
                                  style: Typo.body(skin.textDim,
                                      size: 12, height: 1.45)),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    SectionHeader(
                      title: 'Export',
                      caption: _loading
                          ? 'Counting messages…'
                          : '$_messageCount ${_messageCount == 1 ? 'message' : 'messages'} in SMSGrid',
                    ),
                    const SizedBox(height: 8),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: ListTile(
                        onTap: _busy || _messageCount == 0
                            ? null
                            : () => _export(json: true),
                        leading: Icon(Icons.data_object_rounded,
                            size: 18,
                            color: _messageCount == 0
                                ? skin.textFaint
                                : skin.accent),
                        title: Text(
                          'Export as JSON (restorable)',
                          style: Typo.body(
                            _messageCount == 0 ? skin.textFaint : skin.text,
                            size: 13.5,
                            weight: FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          'One file with sender, full text, time, sent/received, '
                          'read, starred and SIM. Import it on any phone running SMSGrid.',
                          style: Typo.body(skin.textFaint,
                              size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: ListTile(
                        onTap: _busy || _messageCount == 0
                            ? null
                            : () => _export(json: false),
                        leading: Icon(Icons.table_chart_outlined,
                            size: 18,
                            color: _messageCount == 0
                                ? skin.textFaint
                                : skin.textDim),
                        title: Text(
                          'Export as CSV (spreadsheet)',
                          style: Typo.body(
                            _messageCount == 0 ? skin.textFaint : skin.text,
                            size: 13.5,
                            weight: FontWeight.w500,
                          ),
                        ),
                        subtitle: Text(
                          'Opens in Excel or Sheets — and can be imported back here.',
                          style: Typo.body(skin.textFaint,
                              size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ),
                    const SizedBox(height: 20),
                    const SectionHeader(
                      title: 'Import',
                      caption: 'SMSGrid JSON or CSV, or SMS Backup & Restore XML',
                    ),
                    const SizedBox(height: 8),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: ListTile(
                        onTap: _busy ? null : _pickImport,
                        leading: Icon(Icons.file_open_outlined,
                            size: 18, color: skin.textDim),
                        title: Text('Import messages from a file',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Picks a file, checks it and shows what would be added '
                          'before anything is written.',
                          style: Typo.body(skin.textFaint,
                              size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ),
                    if (_preview != null && _bundle != null) ...<Widget>[
                      const SizedBox(height: 14),
                      Glass(
                        padding: const EdgeInsets.all(14),
                        borderColor: skin.accent.withValues(alpha: 0.32),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('Ready to import',
                                style: Typo.body(skin.text, size: 14,
                                    weight: FontWeight.w600)),
                            const SizedBox(height: 6),
                            Text(
                              '${_previewName ?? 'file'} · ${_bundle!.format}',
                              style: Typo.body(skin.textFaint,
                                  size: 11, height: 1.4),
                            ),
                            const SizedBox(height: 12),
                            _fact(skin, 'Messages in file', '${_preview!.total}'),
                            _fact(
                              skin,
                              'New messages',
                              '${_preview!.fresh} (${_preview!.inbound} inbox · ${_preview!.outbound} sent)',
                              emphasis: _preview!.fresh > 0,
                            ),
                            _fact(skin, 'Already in SMSGrid', '${_preview!.duplicates}'),
                            _fact(skin, 'Senders', '${_preview!.senders}'),
                            _fact(skin, 'Date range',
                                _rangeLabel(_preview!.earliest, _preview!.latest)),
                            if (_bundle!.ignored > 0)
                              _fact(skin, 'Skipped entries', '${_bundle!.ignored}'),
                            const SizedBox(height: 10),
                            Text(
                              'Imported messages are re-sorted and re-parsed for '
                              'OTPs, money and reminders; read, starred and SIM are '
                              'kept. They live inside SMSGrid — the phone\'s stock '
                              'SMS app is not changed.',
                              style: Typo.body(skin.textFaint,
                                  size: 11.5, height: 1.45),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: <Widget>[
                                TextButton(
                                  onPressed: _busy
                                      ? null
                                      : () => setState(() {
                                            _bundle = null;
                                            _preview = null;
                                            _previewName = null;
                                          }),
                                  child: const Text('Cancel'),
                                ),
                                const Spacer(),
                                FilledButton(
                                  onPressed: _busy || _preview!.fresh == 0
                                      ? null
                                      : _confirmImport,
                                  child: Text(
                                    _preview!.fresh == 0
                                        ? 'Nothing new to import'
                                        : 'Import ${_preview!.fresh} '
                                            '${_preview!.fresh == 1 ? 'message' : 'messages'}',
                                  ),
                                ),
                              ],
                            ),
                          ],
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
    );
  }

  Widget _fact(Skin skin, String label, String value, {bool emphasis = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 132,
            child: Text(label,
                style: Typo.body(skin.textFaint, size: 11.5, height: 1.35)),
          ),
          Expanded(
            child: Text(
              value,
              style: Typo.body(
                emphasis ? skin.accent : skin.textDim,
                size: 11.5,
                height: 1.35,
                weight: emphasis ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
