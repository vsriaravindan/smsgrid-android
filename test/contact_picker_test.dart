/// The contact picker: every contact loads (no silent 30-row cap), search matches
/// names and numbers, and the A–Z rail jumps to the matching letter.
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/ui/contact_picker_sheet.dart';
import 'package:smsgrid/src/ui/design.dart';

const MethodChannel _kSmsChannel = MethodChannel('test.smsgrid/contacts');
const MethodChannel _kPermissionChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');

List<Map<String, Object?>> _phonebook() {
  final List<Map<String, Object?>> out = <Map<String, Object?>>[];
  const List<String> groups = <String>['Aarav', 'Bala', 'Chitra'];
  for (int g = 0; g < groups.length; g++) {
    for (int i = 1; i <= 15; i++) {
      final String n = i.toString().padLeft(2, '0');
      out.add(<String, Object?>{
        'name': '${groups[g]} $n',
        'number': '+91 98450 $g$n' '00',
      });
    }
  }
  // A number-search hit whose name has no digit from the query.
  out.add(<String, Object?>{'name': 'Zoya Khan', 'number': '+91 98765 43210'});
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<Map<String, Object?>> contacts;
  late int lastLimit;

  setUp(() {
    contacts = _phonebook();
    lastLimit = -1;
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
      if (call.method == 'searchContacts') {
        final Map<Object?, Object?> args =
            call.arguments as Map<Object?, Object?>;
        final int limit = (args['limit'] as num?)?.toInt() ?? 30;
        lastLimit = limit;
        // Mimic the native cursor: a positive limit truncates the phonebook.
        return limit <= 0
            ? contacts
            : contacts.take(limit).toList();
      }
      if (call.method == 'lookupContacts') return <String, String>{};
      return null;
    });
    messenger.setMockMethodCallHandler(_kPermissionChannel, (MethodCall call) async {
      switch (call.method) {
        case 'checkPermissionStatus':
          return 1;
        case 'requestPermissions':
          final List<Object?> asked = call.arguments as List<Object?>;
          return <int, int>{
            for (final Object? value in asked) (value! as num).toInt(): 1,
          };
        default:
          return null;
      }
    });
  });

  tearDown(() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, null);
    messenger.setMockMethodCallHandler(_kPermissionChannel, null);
  });

  Future<void> settle(WidgetTester tester, {int frames = 8}) async {
    for (int i = 0; i < frames; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump(const Duration(milliseconds: 40));
    }
  }

  testWidgets('loads all 46 contacts, not just the first 30, and shows the A–Z rail',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final SmsBridge bridge = SmsBridge(channel: _kSmsChannel);
    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: Scaffold(
          body: ContactPickerSheet(bridge: bridge, skin: Skin.darkSkin),
        ),
      ),
    );
    await settle(tester);

    expect(lastLimit, 0, reason: 'the picker must ask for the whole phonebook');
    expect(find.text('46 contacts'), findsOneWidget);
    expect(find.text('Aarav 01'), findsOneWidget);
    // The 31st+ contact is reachable, which a 30-row response never had.
    expect(find.byKey(const Key('alpha-C')), findsOneWidget);
    expect(find.byKey(const Key('alpha-Z')), findsOneWidget);
  });

  testWidgets('tapping C on the rail jumps to the C contacts', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final SmsBridge bridge = SmsBridge(channel: _kSmsChannel);
    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: Scaffold(
          body: ContactPickerSheet(bridge: bridge, skin: Skin.darkSkin),
        ),
      ),
    );
    await settle(tester);

    expect(find.text('Chitra 01'), findsNothing);
    await tester.tap(find.byKey(const Key('alpha-C')));
    await settle(tester, frames: 4);
    expect(find.text('Chitra 01'), findsOneWidget,
        reason: 'the rail should land on the first C contact');
  });

  testWidgets('search matches both names and phone numbers', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final SmsBridge bridge = SmsBridge(channel: _kSmsChannel);
    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: Scaffold(
          body: ContactPickerSheet(bridge: bridge, skin: Skin.darkSkin),
        ),
      ),
    );
    await settle(tester);

    final Finder search = find.byType(TextField);
    await tester.enterText(search, 'Aarav 01');
    await tester.pump();
    expect(
      find.descendant(of: find.byType(ListView), matching: find.text('Aarav 01')),
      findsOneWidget,
    );
    expect(find.text('1 of 46'), findsOneWidget);
    expect(find.text('Bala 01'), findsNothing);

    await tester.enterText(search, '98765 43210');
    await tester.pump();
    expect(find.text('Zoya Khan'), findsOneWidget,
        reason: 'typing digits must find a contact whose name shares no digits');
    expect(find.text('1 of 46'), findsOneWidget);
  });

  test('letter buckets put Latin A–Z first and numbers/non-Latin under #', () {
    const Contact aarav = (name: 'Aarav', number: '1');
    const Contact zoya = (name: 'zoya', number: '2');
    const Contact numberOnly = (name: 'null', number: '9845012345');
    const Contact tamil = (name: 'அருண்', number: '3');
    expect(contactLetterOf(aarav), 'A');
    expect(contactLetterOf(zoya), 'Z');
    expect(contactLetterOf(numberOnly), '#');
    expect(contactLetterOf(tamil), '#');
    final List<Contact> sorted = <Contact>[numberOnly, zoya, tamil, aarav]
      ..sort(compareContacts);
    expect(sorted.map(contactLetterOf).toList(), <String>['A', 'Z', '#', '#']);
    expect(filterContacts(sorted, '98450').single.number, '9845012345');
  });
}
