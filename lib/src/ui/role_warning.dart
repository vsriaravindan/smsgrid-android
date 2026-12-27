/// The honest pre-flight before asking Android to make SMSGrid the SMS app.
///
/// Android's own chooser says nothing about MMS. Once SMSGrid is the default
/// handler it receives the WAP push for a picture message and, because the app
/// has no MMS stack, cannot fetch or save the picture. The receiver posts a
/// notification after the fact, but the owner deserves the choice before the
/// message is lost — so the warning sits in front of the system prompt, both at
/// launch and on the Settings button.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';

const String kMmsWarningTitle = 'Picture messages are not supported';

const String kMmsWarningBody =
    'If SMSGrid becomes your default SMS app, incoming picture messages (MMS) '
    'will not be saved. SMS and one-time codes keep working. If people send you '
    'pictures, keep your current messaging app as the default — SMSGrid still '
    'sorts, reminds and tracks money without that role.';

Future<bool> confirmDefaultSmsWithMmsWarning(
  BuildContext context, {
  String continueLabel = 'Continue',
}) async {
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext ctx) => AlertDialog(
      title: const Text('Make SMSGrid the default SMS app?'),
      content: const Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            kMmsWarningTitle,
            style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
          ),
          SizedBox(height: 6),
          Text(kMmsWarningBody, style: TextStyle(fontSize: 13, height: 1.4)),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(continueLabel),
        ),
      ],
    ),
  );
  return ok == true;
}
