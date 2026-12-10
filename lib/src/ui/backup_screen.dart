/// Your data: one encrypted file out, the same file back in.
///
/// The app has no recovery path at all otherwise — `allowBackup="false"` and the
/// extraction rules keep the database out of cloud backup *and* out of device
/// transfer, so losing the phone loses the passbook, the reminders and the learned
/// rules. Settings used to reassure the owner that this was deliberate without
/// offering them anything instead. This is the something.
///
/// Two things it deliberately does not do:
///
///  * **It never picks a location.** The file save and the file open go through
///    the system picker, so the owner chooses — on-device, an SD card, or a cloud
///    folder through whatever provider they already trust. The app has no network
///    permission and never learns where the file went.
///  * **It never stores the passphrase.** There is no reset, no hint and no key
///    escrow; a forgotten passphrase means the file is gone. The screen says so in
///    one sentence before the field is typed into, not after.
library;

// ignore_for_file: deprecated_member_use

import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data/backup_codec.dart';
import '../data/store.dart';
import 'design.dart';
import 'shell.dart';

/// One way to move bytes to and from wherever the owner chose.
///
/// Deliberately a single function each: the SAF round-trip is the one part of
/// backup that cannot be tested on a machine with no device, so it is quarantined
/// behind a named seam that the release notes can point at. In this build the
/// picker is not wired yet, so both throw [UnsupportedError] and the screen says
/// so plainly rather than pretending to have saved something.
typedef BackupWriter = Future<String?> Function(String suggestedName, Uint8List bytes);
typedef BackupReader = Future<({String name, Uint8List bytes})?> Function();

class BackupScreen extends StatefulWidget {
  const BackupScreen({
    super.key,
    required this.state,
    this.writer,
    this.reader,
  });

  final AppState state;

  /// Supplied by the platform layer once the SAF bridge exists; injected so this
  /// screen is testable without a device.
  final BackupWriter? writer;
  final BackupReader? reader;

  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  final TextEditingController _pass = TextEditingController();
  final TextEditingController _confirm = TextEditingController();

  bool _busy = false;
  String? _busyLabel;
  String? _error;
  String? _done;

  /// The decrypted file waiting for the owner to confirm the restore.
  BackupPreview? _preview;

  @override
  void dispose() {
    _pass.dispose();
    _confirm.dispose();
    super.dispose();
  }

  bool get _passOk => _pass.text.length >= kMinPassphraseLength;
  bool get _confirmOk => _confirm.text == _pass.text;

  Future<void> _export() async {
    final BackupWriter? writer = widget.writer;
    if (writer == null) {
      setState(() {
        _error = 'Saving a file needs the system file picker, which this build does '
            'not have yet. The encrypted container and its tests are in place.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _busyLabel = 'Encrypting your data…';
      _error = null;
      _done = null;
    });
    try {
      final Uint8List bytes = await widget.state.store.exportBackup(_pass.text);
      _busyLabel = 'Writing the file…';
      setState(() {});
      final String? name = await writer(Store.backupFileName(), bytes);
      if (!mounted) return;
      setState(() {
        _done = name == null
            ? 'Cancelled. Nothing was written.'
            : 'Saved $name — ${_size(bytes.length)}. Keep it somewhere you can '
                'reach if this phone is lost.';
        _pass.clear();
        _confirm.clear();
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Could not write the backup: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseFile() async {
    final BackupReader? reader = widget.reader;
    if (reader == null) {
      setState(() {
        _error = 'Opening a file needs the system file picker, which this build does '
            'not have yet.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _busyLabel = 'Reading the file…';
      _error = null;
      _done = null;
      _preview = null;
    });
    try {
      final ({String name, Uint8List bytes})? picked = await reader();
      if (picked == null) return;
      _busyLabel = 'Checking the passphrase…';
      setState(() {});
      final BackupPreview preview =
          await widget.state.store.inspectBackup(picked.bytes, _pass.text);
      if (!mounted) return;
      setState(() => _preview = preview);
    } on BackupBadPassphrase {
      if (!mounted) return;
      setState(() => _error = 'That is not the passphrase this file was made with. '
          'Nothing was changed.');
    } on BackupFormatTooNew {
      if (!mounted) return;
      setState(() => _error = 'This file was made by a newer version of SMSGrid. '
          'Update the app to restore it.');
    } on BackupCorrupt catch (e) {
      if (!mounted) return;
      setState(() => _error = 'This file is damaged and cannot be restored ($e).');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Could not read that file: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _apply() async {
    final BackupPreview? preview = _preview;
    if (preview == null) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Restoring…';
      _error = null;
    });
    try {
      final Map<String, int> added = await widget.state.store.applyBackup(preview.payload);
      if (!mounted) return;
      setState(() {
        _preview = null;
        _pass.clear();
        _confirm.clear();
        _done = added['messages'] == 0
            ? 'Nothing to add — this file is already in this app.'
            : 'Restored ${added['messages']} messages, ${added['transactions'] ?? 0} '
                'payments and ${added['reminders'] ?? 0} reminders.';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Could not restore: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes bytes';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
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
                      child: Text('Back up and restore',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Typo.title(skin.text, size: 17)),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                  children: <Widget>[
                    Text(
                      'One file holds your messages, passbook, reminders and the rules '
                      'you taught the app. It is encrypted with a passphrase you choose.',
                      style: Typo.body(skin.textDim, size: 12, height: 1.5),
                    ),
                    const SizedBox(height: 14),
                    Glass(
                      padding: const EdgeInsets.all(14),
                      borderColor: skin.accent.withValues(alpha: 0.28),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Icon(Icons.lock_outline_rounded, size: 16, color: skin.accent),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'There is no reset and no recovery. If you forget this '
                              'passphrase, the file cannot be opened — not by you and not '
                              'by us. Write it down somewhere safe.',
                              style: Typo.body(skin.textDim, size: 11.5, height: 1.5),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 18),
                    const SectionHeader(title: 'Passphrase'),
                    const SizedBox(height: 8),
                    Glass(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                      child: TextField(
                        controller: _pass,
                        obscureText: true,
                        onChanged: (_) => setState(() {}),
                        style: Typo.body(skin.text, size: 14),
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          hintText: 'At least $kMinPassphraseLength characters',
                          hintStyle: Typo.body(skin.textFaint, size: 13),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Glass(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
                      child: TextField(
                        controller: _confirm,
                        obscureText: true,
                        onChanged: (_) => setState(() {}),
                        style: Typo.body(skin.text, size: 14),
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          hintText: 'Type it again',
                          hintStyle: Typo.body(skin.textFaint, size: 13),
                        ),
                      ),
                    ),
                    if (_pass.text.isNotEmpty && !_passOk)
                      Padding(
                        padding: const EdgeInsets.only(top: 6, left: 4),
                        child: Text(
                          'A little longer, please — $kMinPassphraseLength characters '
                          'minimum.',
                          style: Typo.body(skin.textFaint, size: 11.5),
                        ),
                      ),
                    if (_confirm.text.isNotEmpty && !_confirmOk)
                      Padding(
                        padding: const EdgeInsets.only(top: 6, left: 4),
                        child: Text(
                          'The two passphrases do not match.',
                          style: Typo.body(skin.textFaint, size: 11.5),
                        ),
                      ),
                    const SizedBox(height: 18),
                    const SectionHeader(title: 'Your data'),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: ListTile(
                        onTap: _passOk && _confirmOk && !_busy ? _export : null,
                        leading: Icon(Icons.save_alt_rounded,
                            size: 18,
                            color: _passOk && _confirmOk ? skin.accent : skin.textFaint),
                        title: Text('Back up to a file',
                            style: Typo.body(
                                _passOk && _confirmOk ? skin.text : skin.textFaint,
                                size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Saves one encrypted .sgrid file wherever you choose.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(4),
                      child: ListTile(
                        onTap: _passOk && !_busy ? _chooseFile : null,
                        leading: Icon(Icons.restore_rounded,
                            size: 18,
                            color: _passOk ? skin.textDim : skin.textFaint),
                        title: Text('Restore from a file',
                            style: Typo.body(_passOk ? skin.text : skin.textFaint,
                                size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Adds what is missing. Nothing already here is changed or '
                          'deleted. Needs the passphrase above.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ),
                    if (_busy) ...<Widget>[
                      const SizedBox(height: 18),
                      Row(
                        children: <Widget>[
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          const SizedBox(width: 10),
                          Text(_busyLabel ?? 'Working…',
                              style: Typo.body(skin.textDim, size: 12)),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Encrypting takes a couple of seconds on purpose: a slow key '
                        'derivation is what makes a stolen file expensive to attack.',
                        style: Typo.body(skin.textFaint, size: 11, height: 1.45),
                      ),
                    ],
                    if (_error != null) ...<Widget>[
                      const SizedBox(height: 16),
                      Glass(
                        padding: const EdgeInsets.all(12),
                        borderColor: Colors.redAccent.withValues(alpha: 0.35),
                        child: Text(_error!,
                            style: Typo.body(skin.text, size: 12, height: 1.45)),
                      ),
                    ],
                    if (_done != null) ...<Widget>[
                      const SizedBox(height: 16),
                      Glass(
                        padding: const EdgeInsets.all(12),
                        borderColor: skin.accent.withValues(alpha: 0.35),
                        child: Text(_done!,
                            style: Typo.body(skin.text, size: 12, height: 1.45)),
                      ),
                    ],
                    if (_preview != null) ...<Widget>[
                      const SizedBox(height: 18),
                      const SectionHeader(title: 'Ready to restore'),
                      const SizedBox(height: 8),
                      Glass(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              _previewSummary(_preview!),
                              style: Typo.body(skin.text, size: 12.5, height: 1.5),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: <Widget>[
                                FilledButton.tonal(
                                  onPressed: _apply,
                                  child: Text(_preview!.messagesToAdd == 0
                                      ? 'Add nothing'
                                      : 'Add ${_preview!.messagesToAdd} messages'),
                                ),
                                const SizedBox(width: 10),
                                TextButton(
                                  onPressed: () => setState(() => _preview = null),
                                  child: const Text('Cancel'),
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

  String _previewSummary(BackupPreview p) {
    final String when = p.exportedAt == null
        ? 'an unknown date'
        : p.exportedAt!.split('T').first;
    final String version = (p.appVersion == null || p.appVersion!.isEmpty)
        ? 'an earlier build'
        : 'version ${p.appVersion}';
    return 'Made $when by $version.\n'
        'Holds ${p.messagesInFile} messages and ${p.transactionsInFile} payments.\n'
        '${p.messagesToAdd == 0 ? 'All of it is already here.' : '${p.messagesToAdd} of them are new to this phone.'}';
  }
}
