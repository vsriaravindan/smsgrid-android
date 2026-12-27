/// Writing a message.
///
/// SMSGrid is read-only by design — but it can now be the phone's default SMS app,
/// and an SMS app that cannot answer a `sms:` intent would be a broken default.
/// So sending exists, and it exists only here: a screen the user opened, with a
/// recipient they typed and a draft they wrote.
///
/// A send is only trustworthy when the owner can see who it is going to, so this
/// screen turns an address into a person where it can, forecasts what the message
/// will cost in SMS parts, and says why Send is unavailable instead of offering a
/// dead button.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor package
// newer than this app's dependency floor; migrating is a separate change.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:permission_handler/permission_handler.dart';

import '../app_state.dart';
import '../data/sms_bridge.dart';
import 'contact_picker_sheet.dart';
import 'design.dart';
import 'shell.dart';

/// The characters a single GSM-7 SMS part carries.
const int kSmsPartLength = 160;

/// How many SMS parts [body] is expected to need.
///
/// The native side performs the real split and knows about Unicode, where a part
/// is 70 characters; this is the forecast shown to the owner, so it uses the one
/// rule a person can check for themselves. A message is never zero parts: an
/// empty draft still becomes one SMS the moment it is sent.
int smsPartCount(String body) {
  if (body.isEmpty) return 1;
  return (body.length / kSmsPartLength).ceil();
}

/// The character-and-part line shown under the message field.
String smsCountLabel(String body) {
  final int characters = body.length;
  final int parts = smsPartCount(body);
  final String characterWord = characters == 1 ? 'character' : 'characters';
  final String partWord = parts == 1 ? 'SMS part' : 'SMS parts';
  return '$characters $characterWord · $parts $partWord';
}

/// Whether [to] could be a phone number or shortcode.
///
/// Three digits is enough to rule out a name typed into the wrong field while
/// still accepting every shortcode in use. Whether the destination exists is the
/// platform's answer, not ours, so this deliberately stays a "valid-ish" test.
bool looksLikeRecipient(String to) =>
    to.replaceAll(RegExp(r'[^0-9]'), '').length >= 3;

/// Send one SMS through the platform, asking for permission first, and record
/// the sent message locally.
///
/// Returns null on success, or the owner-facing error sentence on failure.
/// Used by the full compose screen and by the message box inside a sender's
/// conversation, so both paths share the permission handling and the local
/// sent-copy fix.
Future<String?> sendSmsNow({
  required AppState state,
  required String to,
  required String body,
}) async {
  bool granted = false;
  try {
    granted = (await Permission.sms.request()).isGranted;
  } on MissingPluginException {
    granted = false;
  } on PlatformException {
    granted = false;
  } catch (_) {
    granted = false;
  }
  if (!granted) {
    return 'SMS permission was not granted. '
        'Allow SMS in system settings to send.';
  }
  try {
    await state.bridge.sendSms(to: to, body: body);
  } on SmsSendException catch (error) {
    return error.message;
  } catch (error) {
    return error.toString();
  }
  // The SMS has gone out; a local-database hiccup must not make the owner think
  // it failed and send it again.
  try {
    await state.recordSentMessage(to: to, body: body);
  } catch (_) {}
  return null;
}

class ComposeScreen extends StatefulWidget {
  const ComposeScreen({
    super.key,
    required this.state,
    this.initialTo = '',
    this.initialBody = '',
  });

  final AppState state;
  final String initialTo;
  final String initialBody;

  @override
  State<ComposeScreen> createState() => _ComposeScreenState();
}

class _ComposeScreenState extends State<ComposeScreen> {
  late final TextEditingController _to = TextEditingController(text: widget.initialTo);
  late final TextEditingController _body =
      TextEditingController(text: widget.initialBody);
  bool _sending = false;
  String? _error;

  /// The name the current recipient resolved to, and the exact address it belongs
  /// to. Keeping the address beside the name is what stops a stale label from
  /// claiming a number the owner has already edited away.
  String _namedAddress = '';
  String? _contactName;
  Timer? _nameDebounce;

  @override
  void initState() {
    super.initState();
    _to.addListener(_onRecipientChanged);
    _body.addListener(_onBodyChanged);
    // A `sms:` intent arrives with the number already filled in, so its name is
    // resolved once here rather than waiting for an edit that may never come.
    final String initial = _to.text.trim();
    if (looksLikeRecipient(initial)) unawaited(_resolveName(initial));
  }

  @override
  void dispose() {
    _nameDebounce?.cancel();
    _to.removeListener(_onRecipientChanged);
    _body.removeListener(_onBodyChanged);
    _to.dispose();
    _body.dispose();
    super.dispose();
  }

  void _onRecipientChanged() {
    final String to = _to.text.trim();
    _nameDebounce?.cancel();
    // Drop a name the moment the address stops matching it: an out-of-date name
    // is worse than none, because it tells the owner they are messaging the wrong
    // person and they would believe it.
    final bool stale = _contactName != null && to != _namedAddress;
    setState(() {
      if (stale) {
        _contactName = null;
        _namedAddress = '';
      }
    });
    if (!looksLikeRecipient(to)) return;
    // 350ms after the last keystroke: a phone number is typed digit by digit, and
    // a provider lookup per digit is fourteen queries to label one address.
    _nameDebounce = Timer(
      const Duration(milliseconds: 350),
      () => unawaited(_resolveName(to)),
    );
  }

  /// Nothing to rebuild beyond the Send state and the character counter.
  void _onBodyChanged() => setState(() {});

  /// The name to show, or null when there is nothing truthful to show.
  ///
  /// A provider that answers with a blank string is answering "no name"; rendering
  /// it would produce "Messaging " with nothing after it. The same guard protects
  /// a cached "null" that some providers return for an unnamed contact.
  String? get _displayName {
    final String name = (_contactName ?? '').trim();
    if (name.isEmpty || name.toLowerCase() == 'null') return null;
    return name;
  }

  Future<void> _resolveName(String address) async {
    await widget.state.resolveContactNames(<String>[address]);
    if (!mounted) return;
    // Another keystroke may have moved on while the provider was answering.
    if (_to.text.trim() != address) return;
    final String resolved = (widget.state.contactNameFor(address) ?? '').trim();
    setState(() {
      _namedAddress = address;
      // A null answer is not proof there is no contact — the permission may be
      // off — so a name the picker just supplied is kept rather than erased.
      if (resolved.isNotEmpty) _contactName = resolved;
    });
  }

  Future<void> _pickContact() async {
    final Skin skin = SkinScope.of(context);
    final ({String name, String number})? picked = await ContactPickerSheet.show(
      context,
      bridge: widget.state.bridge,
      skin: skin,
    );
    if (picked == null || !mounted) return;
    final String number = picked.number.trim();
    final String name = picked.name.trim();
    _to.value = TextEditingValue(
      text: number,
      selection: TextSelection.collapsed(offset: number.length),
    );
    if (name.isEmpty) return;
    // The picker already knows the name, so show it now rather than leaving the
    // owner to wonder whether their tap took until a lookup confirms it.
    setState(() {
      _namedAddress = number;
      _contactName = name;
    });
  }

  /// What is missing before Send, or null when nothing is.
  ///
  /// Send is disabled in exactly these states, and a disabled button that does not
  /// say what it wants is a dead end: the owner taps, nothing happens, and there
  /// is no way to learn why. A blank draft says nothing — there is nothing to fix
  /// yet — but once either field has content, the missing half is named.
  String? _blocker() {
    final String to = _to.text.trim();
    final String body = _body.text.trim();
    if (to.isEmpty && body.isEmpty) return null;
    if (to.isEmpty) return 'Add a recipient to send.';
    if (!looksLikeRecipient(to)) return 'A recipient needs at least three digits.';
    if (body.isEmpty) return 'Add a message to send.';
    return null;
  }

  /// Send is live only for a draft that has something to send.
  ///
  /// This is deliberately stricter than [_blocker] being null: a blank screen has
  /// nothing to complain about, so it has no blocker to show, but it also has no
  /// message and must not offer a live Send.
  bool get _canSend {
    if (_sending) return false;
    if (_to.text.trim().isEmpty || _body.text.trim().isEmpty) return false;
    return _blocker() == null;
  }

  Future<void> _send() async {
    final String to = _to.text.trim();
    final String body = _body.text;
    final String? blocker = _blocker();
    if (blocker != null) {
      // The button should already be disabled, but a programmatic call or a race
      // between the build and the tap must not send a half-written message.
      setState(() => _error = blocker);
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    final String? error = await sendSmsNow(
      state: widget.state,
      to: to,
      body: body,
    );
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _sending = false;
        _error = error;
      });
      return;
    }
    Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final String? blocker = _blocker();
    final String? contactName = _displayName;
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
                      icon: Icons.close_rounded,
                      tooltip: 'Close',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'New message',
                        style: Typo.title(skin.text, size: 17),
                      ),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: <Widget>[
                    Glass(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Expanded(
                                child: TextField(
                                  controller: _to,
                                  keyboardType: TextInputType.phone,
                                  textInputAction: TextInputAction.next,
                                  style: Typo.body(skin.text, size: 14),
                                  decoration: const InputDecoration(
                                    labelText: 'To',
                                    hintText: 'Phone number or shortcode',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              // Beside the field rather than inside it: the field
                              // already sits on a Glass surface, and a suffix icon
                              // inside Material's filled input would nest a second
                              // surface inside the first.
                              RoundButton(
                                icon: Icons.person_search_rounded,
                                tooltip: 'Pick from contacts',
                                color: skin.accent,
                                onPressed: _pickContact,
                              ),
                            ],
                          ),
                          if (contactName != null)
                            Padding(
                              padding: const EdgeInsets.only(left: 2, top: 4),
                              child: Row(
                                children: <Widget>[
                                  Icon(
                                    Icons.person_rounded,
                                    size: 13,
                                    color: skin.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      'Messaging $contactName',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Typo.body(skin.textDim, size: 12.5),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          TextField(
                            controller: _body,
                            minLines: 5,
                            maxLines: 12,
                            style: Typo.body(skin.text, size: 14, height: 1.5),
                            decoration: const InputDecoration(
                              labelText: 'Message',
                              hintText: 'Type your message',
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            smsCountLabel(_body.text),
                            style: Typo.body(skin.textDim, size: 11.5),
                          ),
                          const SizedBox(height: 2),
                          // Stated before it matters: the phone divides a long
                          // draft itself, and an owner surprised by a multi-part
                          // charge would rightly blame the app.
                          Text(
                            'Long messages are sent as multiple parts.',
                            style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                          ),
                        ],
                      ),
                    ),
                    if (_error != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(_error!, style: Typo.body(Neon.red, size: 12)),
                    ],
                    if (blocker != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(blocker, style: Typo.body(Neon.red, size: 12)),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: _canSend ? _send : null,
                        style: FilledButton.styleFrom(
                          backgroundColor: Neon.cyan,
                          foregroundColor: Neon.ink,
                          disabledBackgroundColor: skin.line,
                          disabledForegroundColor: skin.textFaint,
                          elevation: _canSend ? 6 : 0,
                          shadowColor: Neon.cyan.withValues(alpha: 0.85),
                          padding: const EdgeInsets.symmetric(vertical: 14),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                            side: _canSend
                                ? BorderSide(
                                    color: Colors.white.withValues(alpha: 0.5),
                                    width: 0.8,
                                  )
                                : BorderSide.none,
                          ),
                        ),
                        child: _sending
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Neon.ink,
                                ),
                              )
                            : const Text('Send'),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'SMSGrid sends only when you ask it to. '
                      'It never sends anything on its own.',
                      style: Typo.body(skin.textFaint, size: 11, height: 1.4),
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
