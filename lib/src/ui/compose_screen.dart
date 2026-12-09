/// Writing a message.
///
/// SMSGrid is read-only by design — but it can now be the phone's default SMS app,
/// and an SMS app that cannot answer a `sms:` intent would be a broken default.
/// So sending exists, and it exists only here: a screen the user opened, with a
/// recipient they typed and a draft they wrote.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor package
// newer than this app's dependency floor; migrating is a separate change.

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import '../app_state.dart';
import '../data/sms_bridge.dart';
import 'design.dart';
import 'shell.dart';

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
  late final TextEditingController _body = TextEditingController(text: widget.initialBody);
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _to.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final String to = _to.text.trim();
    final String body = _body.text;
    if (to.isEmpty || body.isEmpty) {
      setState(() => _error = 'A recipient and a message are both required.');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      final PermissionStatus status = await Permission.sms.request();
      if (!status.isGranted) {
        setState(() {
          _sending = false;
          _error = 'SMS permission was not granted.';
        });
        return;
      }
      await widget.state.bridge.sendSms(to: to, body: body);
      if (!mounted) return;
      Navigator.of(context).pop();
    } on SmsSendException catch (error) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = error.message;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = error.toString();
      });
    }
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
                padding: const EdgeInsets.fromLTRB(12, 8, 16, 6),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.close_rounded,
                      tooltip: 'Close',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 6),
                    Expanded(child: Text('New message', style: Typo.title(skin.text, size: 17))),
                  ],
                ),
              ),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: <Widget>[
                    Glass(
                      padding: const EdgeInsets.all(14),
                      child: TextField(
                        controller: _to,
                        keyboardType: TextInputType.phone,
                        style: Typo.body(skin.text, size: 14),
                        decoration: const InputDecoration(labelText: 'To'),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.all(14),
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
                    if (_error != null) ...<Widget>[
                      const SizedBox(height: 10),
                      Text(_error!, style: Typo.body(skin.danger, size: 12)),
                    ],
                    const SizedBox(height: 16),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: _sending ? null : _send,
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        child: _sending
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Text('Send'),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'SMSGrid sends only when you ask it to. It never sends anything on its own.',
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
