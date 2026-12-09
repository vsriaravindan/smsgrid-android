/// How the app explains the default-SMS button.
///
/// This is the one part of that story that can be pinned down without a device:
/// the owner reports the sentence they see, so the sentence has to name the
/// requirement Android objected to. A message that could describe any failure
/// tells them nothing and tells us less.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/role_outcome.dart';

/// A phone where every requirement is met and Google Messages is in charge.
Map<String, Object?> goodReport({
  bool hasSendToActivity = true,
  bool hasDeliverReceiver = true,
  bool hasWapPushReceiver = true,
  bool hasRespondService = true,
  bool hasReadSms = true,
  bool roleAvailable = true,
  bool roleRequestResolves = true,
}) {
  return <String, Object?>{
    'sdk': 34,
    'package': 'app.smsgrid.smsgrid',
    'isDefault': false,
    'currentDefaultSms': 'com.google.android.apps.messaging',
    'roleAvailable': roleAvailable,
    'roleHeld': false,
    'hasSendToActivity': hasSendToActivity,
    'hasDeliverReceiver': hasDeliverReceiver,
    'hasWapPushReceiver': hasWapPushReceiver,
    'hasRespondService': hasRespondService,
    'hasReadSms': hasReadSms,
    'roleRequestResolves': roleRequestResolves,
    'roleRequestResolver': roleRequestResolves
        ? 'com.google.android.permissioncontroller'
        : null,
  };
}

void main() {
  group('device checks', () {
    test('a healthy phone passes every row', () {
      final List<RoleCheck> checks = roleChecks(goodReport());
      expect(checks, hasLength(7));
      expect(checks.every((RoleCheck c) => c.ok), isTrue,
          reason: checks.map((RoleCheck c) => '${c.label}=${c.ok}').join(', '));
      expect(roleChecksAllPass(goodReport()), isTrue);
    });

    test('a missing delivery receiver is named, not just counted', () {
      final List<RoleCheck> checks =
          roleChecks(goodReport(hasDeliverReceiver: false));
      final RoleCheck row = checks.firstWhere((RoleCheck c) => !c.ok);
      expect(row.label, 'Incoming SMS receiver');
      expect(row.hint, isNotNull, reason: 'a failed row must say what to do');
      expect(roleChecksAllPass(goodReport(hasDeliverReceiver: false)), isFalse);
    });

    test('each missing component fails its own row', () {
      final Map<String, String> cases = <String, String>{
        'hasSendToActivity': 'Compose activity for sms: links',
        'hasDeliverReceiver': 'Incoming SMS receiver',
        'hasWapPushReceiver': 'MMS receiver — required to qualify; MMS is not read',
        'hasRespondService': 'Reply-from-notification service',
        'hasReadSms': 'SMS access granted to SMSGrid',
      };
      for (final MapEntry<String, String> entry in cases.entries) {
        final Map<String, Object?> report = goodReport();
        report[entry.key] = false;
        final List<RoleCheck> failed =
            roleChecks(report).where((RoleCheck c) => !c.ok).toList();
        expect(failed, hasLength(1), reason: entry.key);
        expect(failed.single.label, entry.value);
      }
    });

    test('the MMS row never claims MMS is read', () {
      final RoleCheck mms = roleChecks(goodReport())
          .firstWhere((RoleCheck c) => c.label.toLowerCase().contains('mms'));
      expect(mms.label.toLowerCase(), contains('not read'));
    });

    test('a phone with no role says so on the role row', () {
      final List<RoleCheck> checks = roleChecks(
        goodReport(roleAvailable: false, roleRequestResolves: false),
      );
      final Iterable<RoleCheck> failed = checks.where((RoleCheck c) => !c.ok);
      expect(failed.map((RoleCheck c) => c.label),
          containsAll(<String>['Android offers an SMS role on this phone']));
      expect(failed.every((RoleCheck c) => c.hint != null), isTrue);
    });
  });

  group('what the button says', () {
    test('a role prompt that opened names the app still in charge', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_prompt',
        isDefault: false,
        currentDefault: 'com.google.android.apps.messaging',
        report: goodReport(),
      );
      expect(message, contains('choose your SMS app'));
      expect(message, contains('Google Messages'));
      // When every requirement passes, a prompt that never appears is the
      // phone hiding it, and the message has to offer that route.
      expect(message, contains('Open Android Default apps'));
    });

    test('the hidden-prompt advice is withheld when a check fails', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_prompt',
        isDefault: false,
        currentDefault: 'com.google.android.apps.messaging',
        report: goodReport(hasDeliverReceiver: false),
      );
      expect(message, contains('choose your SMS app'));
      expect(message, isNot(contains('hides it')),
          reason: 'the checklist already names the real failure');
    });

    test('no current default is not reported as an app name', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_prompt',
        isDefault: false,
        currentDefault: 'none',
        report: goodReport(),
      );
      expect(message, isNot(contains('Android still uses')));
    });

    test('a refused prompt names the exception and the fallback', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_error:SecurityException+settings',
        isDefault: false,
        currentDefault: 'com.google.android.apps.messaging',
        report: goodReport(),
      );
      expect(message, contains('SecurityException'));
      expect(message, contains('Default apps screen'));
    });

    test('a settings fallback that also failed sends the owner by hand', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_error:ActivityNotFoundException+settings_failed',
        isDefault: false,
        currentDefault: 'none',
        report: goodReport(),
      );
      expect(message, contains('ActivityNotFoundException'));
      expect(message, contains('by hand'));
    });

    test('a phone with no role is described as a phone fact', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_unavailable+settings',
        isDefault: false,
        currentDefault: 'com.samsung.android.messaging',
        report: goodReport(roleAvailable: false, roleRequestResolves: false),
      );
      expect(message, contains('has no SMS role'));
      expect(message, contains('Samsung Messages'));
    });

    test('the older dialog code is not confused with the role prompt', () {
      final String message = roleOutcomeMessage(
        outcome: 'change_dialog_no_role',
        isDefault: false,
        currentDefault: 'com.android.mms',
        report: goodReport(roleAvailable: false, roleRequestResolves: false),
      );
      expect(message, contains('older change-app dialog'));
    });

    test('holding the role wins over any stale outcome', () {
      final String message = roleOutcomeMessage(
        outcome: 'role_error:SecurityException',
        isDefault: true,
        currentDefault: 'app.smsgrid.smsgrid',
        report: goodReport(),
      );
      expect(message, contains('now your default SMS app'));
    });

    test('an unknown code says it does not know, rather than nothing', () {
      final String message = roleOutcomeMessage(
        outcome: 'something_new',
        isDefault: false,
        currentDefault: 'com.google.android.apps.messaging',
        report: goodReport(),
      );
      expect(message, contains('Nothing opened'));
      expect(message, contains('Google Messages'));
    });
  });

  group('the only outcome the app can observe', () {
    test('a granted role is stated as done', () {
      final String message = roleOutcomeMessage(
        outcome: 'returned:granted',
        isDefault: true,
        currentDefault: 'app.smsgrid.smsgrid',
        report: goodReport(),
      );
      expect(message, contains('now your default SMS app'));
    });

    test('coming back without it names the app still in charge', () {
      final String message = roleOutcomeMessage(
        outcome: 'returned:not_default',
        isDefault: false,
        currentDefault: 'com.samsung.android.messaging',
        report: goodReport(),
      );
      expect(message, contains('came back without changing'));
      expect(message, contains('Samsung Messages'));
      expect(message, contains('Open Android Default apps'));
    });

    test('a dismissed chooser is not blamed on the app', () {
      final String message = roleOutcomeMessage(
        outcome: 'returned:not_default',
        isDefault: false,
        currentDefault: 'none',
        report: goodReport(hasDeliverReceiver: false),
      );
      expect(message, contains('dismissed'));
      expect(message, isNot(contains('packaging fault')));
    });
  });

  group('the line that outlives the snackbar', () {
    test('is empty once the role is held', () {
      expect(
        roleAttemptLine(
          outcome: 'role_prompt',
          isDefault: true,
          currentDefault: 'app.smsgrid.smsgrid',
          report: goodReport(),
        ),
        isEmpty,
      );
    });

    test('keeps the raw code and the resolver for a screenshot', () {
      final String line = roleAttemptLine(
        outcome: 'role_prompt',
        isDefault: false,
        currentDefault: 'com.google.android.apps.messaging',
        report: goodReport(),
      );
      expect(line, contains('role_prompt'));
      expect(line, contains('Google Messages'));
      expect(line, contains('com.google.android.permissioncontroller'));
    });

    test('says so when nothing answers the prompt', () {
      final String line = roleAttemptLine(
        outcome: 'role_unavailable+settings',
        isDefault: false,
        currentDefault: 'none',
        report: goodReport(roleAvailable: false, roleRequestResolves: false),
      );
      expect(line, contains('no screen answers the role prompt'));
      expect(line, contains('no app at all'));
    });

    test('never asked is a state, not a blank', () {
      final String line = roleAttemptLine(
        outcome: '',
        isDefault: false,
        currentDefault: 'none',
        report: goodReport(),
      );
      expect(line, contains('never asked'));
    });
  });

  group('package names', () {
    test('the stock SMS apps are translated', () {
      expect(prettySmsPackage('com.google.android.apps.messaging'), 'Google Messages');
      expect(prettySmsPackage('com.samsung.android.messaging'), 'Samsung Messages');
      expect(prettySmsPackage('com.android.mms'), 'Messages (system)');
    });

    test('an unknown package is shown as itself, not blank', () {
      expect(prettySmsPackage('com.example.sms'), 'com.example.sms');
      expect(prettySmsPackage(''), 'no app at all');
      expect(prettySmsPackage('none'), 'no app at all');
    });
  });
}
