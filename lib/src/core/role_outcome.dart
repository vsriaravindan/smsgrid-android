/// What the phone said when SMSGrid asked to be the default SMS app, said back
/// in words the owner can act on.
///
/// This lives outside the settings screen because it is the one piece of the
/// default-SMS story that can be pinned down without a device: the app has to
/// name the requirement that failed instead of leaving a dead button looking
/// exactly like a working one. Strings in, strings out, so the naming is
/// testable.
library;

/// One row of the device checklist.
///
/// [hint] is what to do when the row fails. A red cross on its own is only a
/// better-looking dead end.
class RoleCheck {
  const RoleCheck(this.label, this.ok, {this.hint});

  final String label;
  final bool ok;
  final String? hint;
}

/// The checklist shown under the button: one row per thing Android requires
/// before it will offer the SMS role, plus the two things that make the app
/// usable once it has it.
///
/// Labels are the *requirement*, not the class that implements it. "Incoming SMS
/// receiver" tells the owner which piece of Android is unhappy;
/// "SmsDeliverReceiver" does not.
List<RoleCheck> roleChecks(Map<String, Object?> report) {
  const String brokenManifest = 'This is a packaging fault — reinstall the release APK.';
  return <RoleCheck>[
    RoleCheck(
      'Compose activity for sms: links',
      report['hasSendToActivity'] == true,
      hint: brokenManifest,
    ),
    RoleCheck(
      'Incoming SMS receiver',
      report['hasDeliverReceiver'] == true,
      hint: brokenManifest,
    ),
    // Declared only so Android will consider the app at all. Saying "MMS
    // receiver" without that caveat reads as MMS support, which does not exist.
    RoleCheck(
      'MMS receiver — required to qualify; MMS is not read',
      report['hasWapPushReceiver'] == true,
      hint: brokenManifest,
    ),
    RoleCheck(
      'Reply-from-notification service',
      report['hasRespondService'] == true,
      hint: brokenManifest,
    ),
    RoleCheck(
      'SMS access granted to SMSGrid',
      report['hasReadSms'] == true,
      hint: 'Allow Messages in system settings, then try again.',
    ),
    RoleCheck(
      'Android offers an SMS role on this phone',
      report['roleAvailable'] == true,
      hint: 'This build has no SMS role. Set the SMS app by hand in Default apps.',
    ),
    RoleCheck(
      'Android has a screen for the role prompt',
      report['roleRequestResolves'] == true,
      hint: 'No default-apps chooser answers here. Use Default apps by hand.',
    ),
  ];
}

/// True when the device reports nothing wrong with our claim to the role.
///
/// Used to decide whether "the prompt opened but nothing changed" is a phone
/// problem or an app problem — the two need different instructions.
bool roleChecksAllPass(Map<String, Object?> report) =>
    roleChecks(report).every((RoleCheck c) => c.ok);

/// Package names are not user-facing; the handful of SMS apps that show up in
/// this line are worth translating.
String prettySmsPackage(String pkg) {
  final String name = pkg.trim();
  if (name.isEmpty || name == 'none') return 'no app at all';
  return switch (name) {
    'com.google.android.apps.messaging' => 'Google Messages',
    'com.android.mms' => 'Messages (system)',
    'com.samsung.android.messaging' => 'Samsung Messages',
    'com.miui.smsextra' || 'com.android.mms.service' => 'the system SMS app',
    'com.oneplus.mms' || 'com.oplus.mms' => 'the system SMS app',
    'com.transsion.mms' => 'the system SMS app',
    'com.vivo.mms' || 'com.bbk.mms' => 'the system SMS app',
    _ => name,
  };
}

/// "Android still uses Google Messages.", or nothing when there is no answer.
String _stillUsing(String currentDefault) {
  if (currentDefault.isEmpty || currentDefault == 'none') return '';
  return ' Android still uses ${prettySmsPackage(currentDefault)}.';
}

/// The sentence shown right after the button is tapped.
///
/// [outcome] is the platform's own code (see `SmsRoles.requestRole`), kept as a
/// closed set: a code the app invents here would be a code nobody can look up.
String roleOutcomeMessage({
  required String outcome,
  required bool isDefault,
  required String currentDefault,
  required Map<String, Object?> report,
}) {
  if (isDefault) return 'SMSGrid is now your default SMS app.';

  // The owner went to the chooser and came back. This is the only outcome the app
  // can actually observe, so it is reported as plainly as possible.
  if (outcome.startsWith('returned:')) {
    if (outcome.endsWith('granted')) {
      return 'SMSGrid is now your default SMS app. New messages come straight here.';
    }
    return 'Android came back without changing the SMS app'
        '${currentDefault.isEmpty || currentDefault == 'none' ? '' : ' — it is still ${prettySmsPackage(currentDefault)}'}. '
        'Either the chooser was dismissed, or this phone did not show it. '
        'Use "Open Android Default apps" below and pick SMSGrid by hand.';
  }

  // Codes arrive as `code`, `code+settings`, or `role_error:Exception+settings`.
  // Take both decorations off before matching, or every fallback code falls
  // through to "Nothing opened" and hides the reason it exists.
  final String code = outcome.split(':').first.split('+').first;
  final String uses = _stillUsing(currentDefault);
  final bool phoneWillNotAsk = roleChecksAllPass(report) && currentDefault.isNotEmpty;
  final String hidden = phoneWillNotAsk
      ? ' If no prompt appeared, this phone hid it — use "Open Android Default apps" below.'
      : '';

  final String body = switch (code) {
    'already_default' => 'SMSGrid is already your default SMS app.',
    'role_prompt' =>
      'Android opened its own "choose your SMS app" screen. Pick SMSGrid there, then come back.$uses$hidden',
    'change_dialog' =>
      'Android opened its change-app dialog. Choose SMSGrid there.$uses$hidden',
    'change_dialog_no_role' =>
      'This Android build has no SMS role, so the older change-app dialog was opened instead.$uses',
    'role_unavailable' =>
      'Android has no SMS role to grant on this phone, so the Default apps screen was opened instead.$uses',
    'no_change_dialog' =>
      'Android would not open its change-app dialog, so the Default apps screen was opened instead.$uses',
    'unsupported' => 'This build has no Android side to ask, so nothing was opened.',
    'unknown' => 'Android did not say what happened. Nothing may have opened.',
    _ when code == 'role_error' =>
      'Android refused to open its role prompt (${_detail(outcome)}), so the Default apps screen was opened instead.$uses',
    _ when code == 'error' => 'The request failed: ${_detail(outcome)}.',
    _ => 'Nothing opened.$uses',
  };

  // A settings fallback can itself fail; say so rather than sending the owner to
  // a screen that will not appear.
  if (outcome.endsWith('settings_failed')) {
    return '$body The settings screen could not be opened either: go to Settings > '
        'Apps > Default apps by hand.';
  }
  return body;
}

/// The line that stays in Settings after the snackbar is gone.
///
/// The owner reports what the app says; a message that vanishes with the
/// snackbar cannot be reported. Empty once the role is actually held.
String roleAttemptLine({
  required String outcome,
  required bool isDefault,
  required String currentDefault,
  required Map<String, Object?> report,
}) {
  if (isDefault) return '';
  final String shown = outcome.isEmpty ? 'never asked' : outcome;
  final String resolver = '${report['roleRequestResolver'] ?? ''}';
  final String where = resolver.isEmpty
      ? 'no screen answers the role prompt'
      : 'role prompt opens in $resolver';
  return 'Last attempt: $shown · ${prettySmsPackage(currentDefault)} is the SMS app · $where';
}

/// The part after the colon in a code like `role_error:SecurityException+settings`.
String _detail(String outcome) {
  final String afterColon =
      outcome.contains(':') ? outcome.substring(outcome.indexOf(':') + 1) : outcome;
  return afterColon.split('+').first;
}
