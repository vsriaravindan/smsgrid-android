/// The compose screen: who the message goes to, and whether sending is safe.
///
/// Everything here goes through a fake `MethodChannel` rather than a hand-written
/// bridge class. `SmsBridge` takes a channel, so the tests exercise the real
/// bridge — including its PlatformException to SmsSendException translation — and
/// replace only the phone underneath it.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor package
// newer than this app's dependency floor; migrating is a separate change.

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/ui/compose_screen.dart';
import 'package:smsgrid/src/ui/contact_picker_sheet.dart';
import 'package:smsgrid/src/ui/design.dart';

const MethodChannel _kSmsChannel = MethodChannel('test.smsgrid/sms');
const MethodChannel _kPermissionChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');

/// A phone that answers only the calls compose makes.
class _Phone {
  _Phone({
    this.contacts = const <Map<String, Object?>>[],
    this.names = const <String, String>{},
  });

  /// What `searchContacts` returns, whatever the query.
  final List<Map<String, Object?>> contacts;

  /// What `lookupContacts` returns, keyed by the address as stored.
  final Map<String, String> names;

  final List<({String to, String body})> sent = <({String to, String body})>[];

  /// When set, `sendSms` fails the way the platform reports a refusal.
  String? sendFailure;

  static const int _granted = 1; // PermissionStatus.granted

  void install() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
      switch (call.method) {
        case 'sendSms':
          final String? failure = sendFailure;
          if (failure != null) {
            throw PlatformException(code: 'send_failed', message: failure);
          }
          final Map<Object?, Object?> args =
              call.arguments as Map<Object?, Object?>;
          sent.add((to: '${args['to']}', body: '${args['body']}'));
          return null;
        case 'searchContacts':
          return contacts;
        case 'lookupContacts':
          return names;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(_kPermissionChannel, (MethodCall call) async {
      switch (call.method) {
        case 'checkPermissionStatus':
          return _granted;
        case 'requestPermissions':
          final List<Object?> asked = call.arguments as List<Object?>;
          return <int, int>{
            for (final Object? value in asked) (value! as num).toInt(): _granted,
          };
        default:
          return null;
      }
    });
    addTearDown(remove);
  }

  void remove() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, null);
    messenger.setMockMethodCallHandler(_kPermissionChannel, null);
  }
}

Widget _harness(Widget home, {Skin skin = Skin.darkSkin}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: themeFor(skin),
    home: SkinScope(skin: skin, child: home),
  );
}

/// Opens compose the way the inbox does: as a route that can actually pop.
class _Host extends StatelessWidget {
  const _Host({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Builder(
          builder: (BuildContext context) => FilledButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (BuildContext _) => ComposeScreen(state: state),
              ),
            ),
            child: const Text('Open compose'),
          ),
        ),
      ),
    );
  }
}

AppState _stateFor(_Phone phone) {
  final AppState state = AppState(bridge: SmsBridge(channel: _kSmsChannel));
  addTearDown(state.dispose);
  return state;
}

Future<void> _openCompose(WidgetTester tester, AppState state) async {
  await tester.pumpWidget(_harness(_Host(state: state)));
  await tester.tap(find.text('Open compose'));
  await tester.pumpAndSettle();
}

FilledButton _send(WidgetTester tester) =>
    tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Send'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('the counter', () {
    test('counts characters in 160-character SMS parts', () {
      final String oneSixty = List<String>.filled(160, 'a').join();
      expect(smsPartCount(''), 1, reason: 'a sent empty body is still one SMS');
      expect(smsPartCount(oneSixty), 1);
      expect(smsPartCount('$oneSixty a'), 2);
      expect(smsPartCount(List<String>.filled(320, 'a').join()), 2);
      expect(smsPartCount(List<String>.filled(321, 'a').join()), 3);

      expect(smsCountLabel('Hi'), '2 characters · 1 SMS part');
      expect(smsCountLabel('$oneSixty a'), '162 characters · 2 SMS parts');
    });

    test('a recipient needs at least three digits', () {
      expect(looksLikeRecipient('+91 98450 12345'), isTrue);
      expect(looksLikeRecipient('555'), isTrue);
      expect(looksLikeRecipient('12'), isFalse);
      expect(looksLikeRecipient('Asha'), isFalse);
    });
  });

  testWidgets('typing a recipient and a message enables Send', (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    final AppState state = _stateFor(phone);
    await tester.pumpWidget(_harness(ComposeScreen(state: state)));

    expect(_send(tester).onPressed, isNull, reason: 'nothing to send yet');

    await tester.enterText(find.byType(TextField).at(0), '98450 12345');
    await tester.enterText(find.byType(TextField).at(1), 'See you at six.');
    await tester.pump();

    expect(_send(tester).onPressed, isNotNull);
    expect(find.text('15 characters · 1 SMS part'), findsOneWidget);

    // Let the debounced name lookup run so no timer outlives the test.
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('picking a contact fills the To field', (WidgetTester tester) async {
    final _Phone phone = _Phone(
      contacts: <Map<String, Object?>>[
        <String, Object?>{'name': 'Asha Rao', 'number': '+919845012345'},
      ],
    )..install();
    final AppState state = _stateFor(phone);
    await tester.pumpWidget(_harness(ComposeScreen(state: state)));

    await tester.tap(find.byTooltip('Pick from contacts'));
    await tester.pumpAndSettle();
    expect(find.text('Choose a contact'), findsOneWidget);

    final Finder search = find.descendant(
      of: find.byType(ContactPickerSheet),
      matching: find.byType(TextField),
    );
    await tester.enterText(search, 'Asha');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(find.text('Asha Rao'), findsOneWidget);
    expect(find.text('+919845012345'), findsOneWidget);

    await tester.tap(find.text('Asha Rao'));
    await tester.pumpAndSettle();

    final TextField to = tester.widget<TextField>(find.byType(TextField).first);
    expect(to.controller?.text, '+919845012345');
    expect(find.byType(ContactPickerSheet), findsNothing);
    expect(find.text('Messaging Asha Rao'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('an empty message shows the inline notice and never sends',
      (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    final AppState state = _stateFor(phone);
    await _openCompose(tester, state);

    await tester.enterText(find.byType(TextField).at(0), '9845012345');
    await tester.pump();

    expect(_send(tester).onPressed, isNull, reason: 'no body to send');
    expect(find.text('Add a message to send.'), findsOneWidget);

    await tester.tap(
      find.widgetWithText(FilledButton, 'Send'),
      warnIfMissed: false,
    );
    await tester.pump();

    expect(phone.sent, isEmpty);
    expect(find.byType(ComposeScreen), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('a refused send shows the reason inline and keeps the draft',
      (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    phone.sendFailure = 'The radio is busy. Try again.';
    final AppState state = _stateFor(phone);
    await _openCompose(tester, state);

    await tester.enterText(find.byType(TextField).at(0), '9845012345');
    await tester.enterText(find.byType(TextField).at(1), 'Hello there');
    await tester.pump();

    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await tester.pumpAndSettle();

    expect(find.text('The radio is busy. Try again.'), findsOneWidget);
    expect(phone.sent, isEmpty);
    expect(find.byType(ComposeScreen), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('an sms: intent prefills the recipient, the draft and the name',
      (WidgetTester tester) async {
    final _Phone phone = _Phone(
      names: <String, String>{'+919845012345': 'Asha Rao'},
    )..install();
    final AppState state = _stateFor(phone);
    await tester.pumpWidget(
      _harness(
        ComposeScreen(
          state: state,
          initialTo: '+919845012345',
          initialBody: 'Running late, reach in 15 minutes.',
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();

    expect(
      tester.widget<TextField>(find.byType(TextField).at(0)).controller?.text,
      '+919845012345',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).at(1)).controller?.text,
      'Running late, reach in 15 minutes.',
    );
    expect(_send(tester).onPressed, isNotNull);
    expect(find.text('Messaging Asha Rao'), findsOneWidget);
  });
}
