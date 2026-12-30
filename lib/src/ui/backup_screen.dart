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
///  * **It never stores the passphrase** for manual files. There is no reset, no
///    hint and no key escrow for a manual backup; a forgotten passphrase means
///    the file is gone. The optional automatic weekly backup additionally keeps
///    its passphrase in Android Keystore so it can run unattended, and turning
///    that option off deletes the stored copy.
///
/// And one thing it does that the owner must understand before they tap:
///
///  * **A restore REPLACES this phone's data with the file's.** The passbook and
///    reminders here are rebuilt from the file, which is the only way to recover a
///    lost phone without folding a stranger's history into a live inbox. The
///    counts and the warning come *before* the confirm tap, because a restore is
///    the one action on this screen that can lose data the owner still has.
library;

// ignore_for_file: deprecated_member_use

import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;

import '../app_state.dart';
import '../data/backup_codec.dart';
import '../data/store.dart';
import 'design.dart';
import 'format.dart';
import 'shell.dart';

/// One way to move bytes to and from wherever the owner chose.
///
/// Deliberately a single function each: the SAF round-trip is the one part of
/// backup that cannot be tested on a machine with no device, so it is quarantined
/// behind a named seam. The platform layer supplies the real pair; when it does
/// not (a widget test, or a build whose bridge has not landed) the screen says so
/// plainly rather than pretending to have saved something.
typedef BackupWriter = Future<String?> Function(String suggestedName, Uint8List bytes);
typedef BackupReader = Future<({String name, Uint8List bytes})?> Function();

/// How strong a backup passphrase looks, for the field on the backup screen.
///
/// Deliberately simple and advisory: the only hard rule is
/// [kMinPassphraseLength]. This just tells a person whether what they typed has
/// the length and variety a file they may need in five years deserves.
({String label, int score}) passphraseStrength(String pass) {
  if (pass.isEmpty) return (label: '', score: 0);
  if (pass.length < kMinPassphraseLength) {
    return (label: 'Too short', score: 1);
  }
  int classes = 0;
  if (RegExp(r'[a-z]').hasMatch(pass)) classes++;
  if (RegExp(r'[A-Z]').hasMatch(pass)) classes++;
  if (RegExp(r'[0-9]').hasMatch(pass)) classes++;
  if (RegExp(r'[^A-Za-z0-9]').hasMatch(pass)) classes++;
  if (pass.length >= 16 && classes >= 3) {
    return (label: 'Strong', score: 4);
  }
  if (pass.length >= 12 && classes >= 2) {
    return (label: 'Good', score: 3);
  }
  if (classes >= 2 || pass.length >= 16) {
    return (label: 'Fair — add length or a symbol', score: 2);
  }
  return (label: 'Weak — mix words, numbers or symbols', score: 1);
}

class BackupScreen extends StatefulWidget {
  const BackupScreen({
    super.key,
    required this.state,
    this.writer,
    this.reader,
  });

  final AppState state;

  /// Supplied by the platform layer; injected so this screen is testable
  /// without a device.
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

  /// The decrypted file, its counts, and the name it was picked under, waiting
  /// for the owner to confirm the replace.
  BackupPreview? _preview;
  String? _previewName;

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
            'not have. Nothing was written.';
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
      if (name != null) {
        await widget.state.recordBackupNow();
      }
      if (!mounted) return;
      setState(() {
        _done = name == null
            ? 'Cancelled. Nothing was written.'
            : 'Saved $name — ${_size(bytes.length)}. Keep it somewhere you can '
                'reach if this phone is lost.';
        _pass.clear();
        _confirm.clear();
      });
    } on PlatformException catch (e) {
      // The transport phrases every refusal for the owner — "Nothing was
      // written", the 64 MB limit, "this build has no file chooser" — so its
      // message is passed through rather than replaced. A code with no message
      // still gets a sentence, because a class name is not an answer.
      if (!mounted) return;
      final String? message = e.message;
      setState(() => _error = (message != null && message.trim().isNotEmpty)
          ? message
          : 'Could not write the file. Nothing was saved.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not write the file. Nothing was saved.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Pick a file, check the passphrase and show what a restore would put here.
  ///
  /// Nothing is written in this step: [Store.inspectBackup] decrypts into memory,
  /// which is what makes it safe to show counts and ask. The owner sees the file
  /// contents next to the warning that they replace what is on this phone.
  Future<void> _chooseFile() async {
    final BackupReader? reader = widget.reader;
    if (reader == null) {
      setState(() {
        _error = 'Opening a file needs the system file picker, which this build does '
            'not have. Nothing was changed.';
      });
      return;
    }
    setState(() {
      _busy = true;
      _busyLabel = 'Reading the file…';
      _error = null;
      _done = null;
      _preview = null;
      _previewName = null;
    });
    try {
      final ({String name, Uint8List bytes})? picked = await reader();
      if (!mounted) return;
      if (picked == null) {
        setState(() {
          _busy = false;
          _done = 'Cancelled. Nothing was read.';
        });
        return;
      }
      _busyLabel = 'Checking the passphrase…';
      setState(() {});
      final BackupPreview preview =
          await widget.state.store.inspectBackup(picked.bytes, _pass.text);
      if (!mounted) return;
      setState(() {
        _preview = preview;
        _previewName = picked.name;
      });
    } on BackupBadPassphrase {
      // The owner is standing at the one moment they are already worried about
      // losing their data. "BackupBadPassphrase" or a GCM tag error would be both
      // alarming and useless; this is what actually happened.
      if (!mounted) return;
      setState(() => _error = 'That passphrase does not open this file. '
          'Nothing here was changed.');
    } on BackupFormatTooNew {
      if (!mounted) return;
      setState(() => _error = 'This file was made by a newer version of SMSGrid. '
          'Update the app to restore it.');
    } on BackupCorrupt {
      if (!mounted) return;
      setState(() => _error = 'This file is damaged and cannot be restored. '
          'Nothing here was changed.');
    } on PlatformException catch (e) {
      // The picker's own refusals (a file over the size cap, a provider that
      // would not hand over the bytes) already carry a sentence for the owner.
      if (!mounted) return;
      final String? message = e.message;
      setState(() => _error = (message != null && message.trim().isNotEmpty)
          ? message
          : 'Could not open that file. Nothing here was changed.');
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not open that file. Nothing here was changed.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Replace this phone's data with the inspected file.
  ///
  /// [Store.applyBackup] is called with `replaceAll: true` on purpose. A merge
  /// would leave rows from before the restore beside the file's, so a phone
  /// recovered from a backup would show messages the file never held and totals
  /// the file cannot explain. Restoring the whole file is the honest meaning of
  /// "restore", and the confirm step above is what makes it safe to do.
  Future<void> _apply() async {
    final BackupPreview? preview = _preview;
    if (preview == null) return;
    setState(() {
      _busy = true;
      _busyLabel = 'Restoring…';
      _error = null;
    });
    try {
      final Map<String, int> added =
          await widget.state.store.applyBackup(preview.payload, replaceAll: true);
      if (!mounted) return;
      final int messages = added['messages'] ?? 0;
      setState(() {
        _preview = null;
        _previewName = null;
        _pass.clear();
        _confirm.clear();
        _done = 'Restored $messages ${messages == 1 ? 'message' : 'messages'}, '
            '${added['transactions'] ?? 0} '
            '${(added['transactions'] ?? 0) == 1 ? 'payment' : 'payments'} and '
            '${added['reminders'] ?? 0} '
            '${(added['reminders'] ?? 0) == 1 ? 'reminder' : 'reminders'} from this '
            'file.';
      });
      // The shell's counters and the last-view snapshots still describe the
      // data that was just replaced: drop the snapshots, bump the version so
      // kept-alive tabs reload, and refresh the counts (best-effort — the data
      // is already restored, so a refresh failure must not be reported as one).
      await widget.state.onDataReplaced();
    } catch (_) {
      if (!mounted) return;
      setState(() => _error = 'Could not restore this file. Nothing here was changed.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _size(int bytes) {
    if (bytes < 1024) return '$bytes bytes';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _count(int n, String one, String many) => '$n ${n == 1 ? one : many}';

  String _lastBackupLine() {
    final int? at = widget.state.lastBackupAt;
    if (at == null) return 'Never backed up yet — make your first file below.';
    final DateTime d = DateTime.fromMillisecondsSinceEpoch(at);
    final int age = widget.state.backupAgeDays ?? 0;
    String two(int v) => v.toString().padLeft(2, '0');
    final String when = '${two(d.day)}-${two(d.month)}-${d.year}';
    final String ago = age <= 0 ? 'today' : '$age ${age == 1 ? 'day' : 'days'} ago';
    return 'Last backup: $when ($ago).';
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
                    const SizedBox(height: 8),
                    // The single most important sentence on the screen: there is no
                    // server, no account and no cloud backup behind this file, so a
                    // file nobody kept is data nobody has.
                    Text(
                      'That file is the only copy — lose this phone without the file '
                      'somewhere you can reach and all of it is gone.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.5),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _lastBackupLine(),
                      style: Typo.body(
                        widget.state.lastBackupAt == null
                            ? skin.danger
                            : skin.textDim,
                        size: 11.5,
                        height: 1.4,
                      ),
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
                    if (_pass.text.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 6),
                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Row(
                          children: <Widget>[
                            Text('Passphrase strength: ',
                                style: Typo.body(skin.textFaint, size: 11.5)),
                            Expanded(
                              child: Text(
                                passphraseStrength(_pass.text).label,
                                style: Typo.body(
                                  passphraseStrength(_pass.text).score >= 3
                                      ? skin.positive
                                      : skin.textDim,
                                  size: 11.5,
                                  weight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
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
                          'Replaces everything on this phone with the file. Shows you '
                          'what it holds before anything is written.',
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
                      const SectionHeader(title: 'Ready to replace this phone'),
                      const SizedBox(height: 8),
                      Glass(
                        padding: const EdgeInsets.all(14),
                        borderColor: Colors.orangeAccent.withValues(alpha: 0.35),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            if (_previewName != null && _previewName!.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 6),
                                child: Text(
                                  _previewName!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Typo.body(skin.textDim, size: 11.5),
                                ),
                              ),
                            Text(
                              _previewSummary(_preview!),
                              style: Typo.body(skin.text, size: 12.5, height: 1.5),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _preview!.messagesInFile == 0
                                  ? 'This file holds no messages, so there is nothing '
                                      'to put here. Pick another file.'
                                  : 'Restoring replaces everything on this phone. '
                                      'Anything here that the file does not hold will be '
                                      'gone.',
                              style: Typo.body(
                                  _preview!.messagesInFile == 0
                                      ? skin.textFaint
                                      : const Color(0xFFE8A33D),
                                  size: 11.5,
                                  height: 1.45),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: <Widget>[
                                // "Replace everything", not "replace 3 messages":
                                // the restore takes the whole file, payments and
                                // reminders included, and a button that names only
                                // messages would understate what the tap does.
                                if (_preview!.messagesInFile > 0)
                                  FilledButton.tonal(
                                    onPressed: _busy ? null : _apply,
                                    child: const Text('Replace everything'),
                                  ),
                                if (_preview!.messagesInFile > 0)
                                  const SizedBox(width: 10),
                                TextButton(
                                  onPressed: () => setState(() {
                                    _preview = null;
                                    _previewName = null;
                                  }),
                                  child: const Text('Cancel'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 18),
                    const SectionHeader(title: 'Automatic backup'),
                    const SizedBox(height: 8),
                    Glass(
                      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  widget.state.autoBackupEnabled
                                      ? 'Weekly backup to Downloads/SMSGrid is on'
                                      : 'Automatic weekly backup',
                                  style: Typo.body(skin.text, size: 12.5,
                                      weight: FontWeight.w600),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  widget.state.autoBackupLastAt != null
                                      ? 'Last automatic backup: ${absoluteTime(widget.state.autoBackupLastAt!)}'
                                      : 'Saves one encrypted file to Downloads/SMSGrid when the app opens, every 7 days. The passphrase is kept in Android Keystore and can be wiped here.',
                                  style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                                ),
                              ],
                            ),
                          ),
                          Switch(
                            value: widget.state.autoBackupEnabled,
                            activeTrackColor: skin.accent,
                            onChanged: _busy
                                ? null
                                : (bool value) async {
                                    if (!value) {
                                      await widget.state.setAutoBackup(false);
                                      if (!mounted) return;
                                      setState(() => _done = 'Automatic backup turned off. '
                                          'The saved passphrase was deleted; existing files stay.');
                                      return;
                                    }
                                    if (!_passOk || !_confirmOk) {
                                      setState(() => _error =
                                          'Enter and confirm a passphrase above first; '
                                          'it unlocks the automatic backups too.');
                                      return;
                                    }
                                    final bool ok = await widget.state
                                        .setAutoBackup(true, passphrase: _pass.text);
                                    if (!mounted) return;
                                    setState(() {
                                      _error = ok
                                          ? null
                                          : 'Could not store the passphrase in Android Keystore.';
                                      _done = ok
                                          ? 'Automatic weekly backup is on.'
                                          : null;
                                      if (ok) {
                                        _pass.clear();
                                        _confirm.clear();
                                      }
                                    });
                                  },
                          ),
                        ],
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

  /// What the file holds, in the owner's terms.
  ///
  /// Deliberately the file's own counts rather than [BackupPreview.messagesToAdd]:
  /// a restore replaces instead of merging, so "new to this phone" is no longer
  /// the number that describes what the confirm tap will do.
  String _previewSummary(BackupPreview p) {
    final String when = p.exportedAt == null
        ? 'an unknown date'
        : p.exportedAt!.split('T').first;
    final String version = (p.appVersion == null || p.appVersion!.isEmpty)
        ? 'an earlier build'
        : 'version ${p.appVersion}';
    return 'Made $when by $version.\n'
        'Holds ${_count(p.messagesInFile, 'message', 'messages')}, '
        '${_count(p.transactionsInFile, 'payment', 'payments')} and '
        '${_count(p.remindersInFile, 'reminder', 'reminders')}.';
  }
}
