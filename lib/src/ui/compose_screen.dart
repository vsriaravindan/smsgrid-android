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
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:permission_handler/permission_handler.dart';

import '../app_state.dart';
import '../data/sms_bridge.dart';
import 'contact_picker_sheet.dart';
import 'design.dart';
import 'format.dart';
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

/// Append the owner's signature without duplicating one already typed in.
String appendSignature(String body, String signature) {
  final String sig = signature.trim();
  if (sig.isEmpty) return body;
  if (body.trimRight().endsWith(sig)) return body;
  return '${body.trimRight()}\n\n$sig';
}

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
  int? subscriptionId,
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
  final String outgoing = appendSignature(body, state.messageSignature);
  final String localKey =
      'local_sent_${DateTime.now().microsecondsSinceEpoch}';
  try {
    await state.bridge.sendSms(
      to: to,
      body: outgoing,
      subscriptionId: subscriptionId ?? state.defaultSimSubscriptionId,
      localKey: localKey,
    );
  } on SmsSendException catch (error) {
    return error.message;
  } catch (error) {
    return error.toString();
  }
  // The SMS has gone out; a local-database hiccup must not make the owner think
  // it failed and send it again.
  try {
    await state.recordSentMessage(
      to: to,
      body: outgoing,
      externalId: localKey,
    );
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
  Timer? _draftDebounce;

  List<Map<String, Object?>> _sims = <Map<String, Object?>>[];
  int? _subscriptionId;
  DateTime? _scheduleAt;
  bool _voiceBusy = false;

  static const String _draftKey = 'compose_draft';

  @override
  void initState() {
    super.initState();
    _subscriptionId = widget.state.defaultSimSubscriptionId;
    _to.addListener(_onRecipientChanged);
    _body.addListener(_onBodyChanged);
    // A `sms:` intent arrives with the number already filled in, so its name is
    // resolved once here rather than waiting for an edit that may never come.
    final String initial = _to.text.trim();
    if (looksLikeRecipient(initial)) unawaited(_resolveName(initial));
    unawaited(_loadDraft());
    unawaited(_loadSims());
  }

  Future<void> _loadSims() async {
    final List<Map<String, Object?>> sims = await widget.state.bridge.listSims();
    if (!mounted) return;
    setState(() => _sims = sims);
  }

  Future<void> _chooseSimPermission() async {
    final PermissionStatus status = await Permission.phone.request();
    if (!mounted) return;
    if (!status.isGranted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Phone permission is needed only to list your SIMs.')),
      );
      return;
    }
    await _loadSims();
  }

  Future<void> _loadDraft() async {
    // A forward / sms: intent starts its own message; a draft is only for a
    // blank Compose the owner closed earlier.
    if (widget.initialTo.trim().isNotEmpty || widget.initialBody.trim().isNotEmpty) {
      return;
    }
    try {
      final String? raw = await widget.state.store.getSetting(_draftKey);
      if (raw == null || raw.isEmpty) return;
      final dynamic decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final String to = '${decoded['to'] ?? ''}';
      final String body = '${decoded['body'] ?? ''}';
      if (to.trim().isEmpty && body.trim().isEmpty) return;
      if (!mounted) return;
      _to.text = to;
      _body.text = body;
    } catch (_) {}
  }

  void _saveDraftSoon() {
    _draftDebounce?.cancel();
    _draftDebounce = Timer(const Duration(milliseconds: 350), () async {
      try {
        final String to = _to.text.trim();
        final String body = _body.text;
        if (to.isEmpty && body.trim().isEmpty) {
          await widget.state.store.deleteSetting(_draftKey);
        } else {
          await widget.state.store.setSetting(
            _draftKey,
            jsonEncode(<String, String>{'to': to, 'body': body}),
          );
        }
      } catch (_) {}
    });
  }

  Future<void> _clearDraft() async {
    _draftDebounce?.cancel();
    try {
      await widget.state.store.deleteSetting(_draftKey);
    } catch (_) {}
  }

  Future<void> _voiceInput() async {
    if (_voiceBusy) return;
    setState(() => _voiceBusy = true);
    final String? text = await widget.state.bridge.recognizeSpeech();
    if (!mounted) return;
    setState(() => _voiceBusy = false);
    if (text == null || text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Voice typing was cancelled or unavailable')),
      );
      return;
    }
    final String current = _body.text;
    final String next = current.trim().isEmpty
        ? text.trim()
        : '${current.trimRight()} ${text.trim()}';
    _body.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
  }

  Future<void> _pickSchedule() async {
    final DateTime now = DateTime.now();
    final DateTime initial = _scheduleAt != null && _scheduleAt!.isAfter(now)
        ? _scheduleAt!
        : now.add(const Duration(hours: 1));
    final DateTime? date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    final TimeOfDay? time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null || !mounted) return;
    final DateTime at =
        DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (!at.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Choose a time in the future')),
      );
      return;
    }
    setState(() => _scheduleAt = at);
  }

  Future<void> _sendScheduled() async {
    final String to = _to.text.trim();
    final String? blocker = _blocker();
    if (blocker != null || _scheduleAt == null) return;
    final String outgoing = appendSignature(_body.text, widget.state.messageSignature);
    final int atMs = _scheduleAt!.millisecondsSinceEpoch;
    final int id = await widget.state.store.addScheduledSms(
      to: to,
      body: outgoing,
      sendAt: atMs,
      subscriptionId: _subscriptionId,
    );
    await widget.state.bridge.scheduleSms(
      id: id,
      atMs: atMs,
      to: to,
      body: outgoing,
      subscriptionId: _subscriptionId,
    );
    await _clearDraft();
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  @override
  void dispose() {
    _nameDebounce?.cancel();
    _draftDebounce?.cancel();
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
    _saveDraftSoon();
  }

  /// Nothing to rebuild beyond the Send state and the character counter.
  void _onBodyChanged() {
    if (mounted) setState(() {});
    _saveDraftSoon();
  }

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
    if (_scheduleAt != null) {
      setState(() => _sending = true);
      try {
        await _sendScheduled();
      } catch (error) {
        if (!mounted) return;
        setState(() {
          _sending = false;
          _error = 'Could not schedule: $error';
        });
      }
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
      subscriptionId: _subscriptionId,
    );
    if (!mounted) return;
    if (error != null) {
      setState(() {
        _sending = false;
        _error = error;
      });
      return;
    }
    await _clearDraft();
    if (!mounted) return;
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
                    const SizedBox(height: 8),
                    if (_sims.length > 1)
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: <Widget>[
                          ChoiceChip(
                            label: Text('Auto SIM',
                                style: Typo.body(skin.textDim, size: 10.5)),
                            selected: _subscriptionId == null,
                            onSelected: (_) => setState(() => _subscriptionId = null),
                          ),
                          for (final Map<String, Object?> sim in _sims)
                            ChoiceChip(
                              label: Text(
                                '${sim['label'] ?? 'SIM'}',
                                style: Typo.body(skin.textDim, size: 10.5),
                              ),
                              selected:
                                  _subscriptionId == ((sim['id'] as num?)?.toInt()),
                              onSelected: (_) => setState(
                                () => _subscriptionId = (sim['id'] as num?)?.toInt(),
                              ),
                            ),
                        ],
                      )
                    else if (_sims.isEmpty)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: _chooseSimPermission,
                          icon: const Icon(Icons.sim_card_outlined, size: 14),
                          label: const Text('Choose SIM',
                              style: TextStyle(fontSize: 11.5)),
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                          ),
                        ),
                      ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          if (widget.state.quickReplies.isNotEmpty) ...<Widget>[
                            SizedBox(
                              height: 32,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: widget.state.quickReplies.length,
                                separatorBuilder: (_, _) => const SizedBox(width: 6),
                                itemBuilder: (BuildContext _, int i) {
                                  final String reply = widget.state.quickReplies[i];
                                  return ActionChip(
                                    label: Text(
                                      reply,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Typo.body(skin.textDim, size: 10.5),
                                    ),
                                    visualDensity: VisualDensity.compact,
                                    backgroundColor:
                                        skin.surface.withValues(alpha: 0.65),
                                    side: BorderSide(color: skin.line),
                                    onPressed: () {
                                      _body.text = reply;
                                      _body.selection = TextSelection.collapsed(
                                        offset: _body.text.length,
                                      );
                                    },
                                  );
                                },
                              ),
                            ),
                            const SizedBox(height: 8),
                          ],
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Expanded(
                                child: TextField(
                                  controller: _body,
                                  minLines: 5,
                                  maxLines: 12,
                                  style: Typo.body(skin.text, size: 14, height: 1.5),
                                  decoration: const InputDecoration(
                                    labelText: 'Message',
                                    hintText: 'Type your message',
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              RoundButton(
                                icon: _voiceBusy
                                    ? Icons.hourglass_top_rounded
                                    : Icons.mic_none_rounded,
                                tooltip: 'Voice typing',
                                onPressed: _voiceBusy ? null : _voiceInput,
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Text(
                            smsCountLabel(
                              appendSignature(
                                _body.text,
                                widget.state.messageSignature,
                              ),
                            ),
                            style: Typo.body(skin.textDim, size: 11.5),
                          ),
                          if (widget.state.messageSignature.isNotEmpty) ...<Widget>[
                            const SizedBox(height: 3),
                            Text(
                              'Signature: ${widget.state.messageSignature}',
                              style: Typo.body(skin.accent, size: 10.5),
                            ),
                          ],
                          const SizedBox(height: 2),
                          // Stated before it matters: the phone divides a long
                          // draft itself, and an owner surprised by a multi-part
                          // charge would rightly blame the app.
                          Text(
                            'Long messages are sent as multiple parts.',
                            style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: <Widget>[
                              OutlinedButton.icon(
                                onPressed: _sending ? null : _pickSchedule,
                                icon: const Icon(Icons.schedule_send_outlined, size: 15),
                                label: Text(
                                  _scheduleAt == null
                                      ? 'Schedule'
                                      : 'Sends ${absoluteTime(_scheduleAt!.millisecondsSinceEpoch)}',
                                  style: const TextStyle(fontSize: 11.5),
                                ),
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(0, 36),
                                  padding: const EdgeInsets.symmetric(horizontal: 10),
                                ),
                              ),
                              if (_scheduleAt != null)
                                IconButton(
                                  tooltip: 'Send now instead',
                                  onPressed: () => setState(() => _scheduleAt = null),
                                  icon: const Icon(Icons.close_rounded, size: 16),
                                ),
                            ],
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
                            : Text(_scheduleAt == null ? 'Send' : 'Schedule message'),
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
