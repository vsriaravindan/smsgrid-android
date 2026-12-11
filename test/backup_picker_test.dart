/// The backup screen's two save branches, and the honest message when there is no
/// picker at all.
///
/// The Storage Access Framework round-trip is the one part of backup that cannot
/// be exercised on a machine with no device, so these tests hold the seam instead:
/// a fake writer is exactly what the real one is behind. What they prove is that
/// the screen says the right thing for each of the three answers it can get —
/// saved, cancelled, unavailable — which is the part a person actually reads.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/backup_codec.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';
import 'package:smsgrid/src/ui/design.dart';

import 'render_screens.dart' as render;

const String kPass = 'correct horse battery';

Widget harness(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: Aurora(child: child)),
    );

/// Every string on screen, so an assertion cannot pass on the wrong widget.
List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RulesEngine engine;
  late Store store;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
    await render.loadFonts();
  });

  // A unique file per test: `inMemoryDatabasePath` is one database per process,
  // and a backup test that inherited another test's rows would be testing the
  // wrong passbook.
  setUp(() async {
    final String dir = Directory.systemTemp.createTempSync('bak_ui').path;
    store = await Store.open(path: '$dir/db.sqlite');
    addTearDown(() async {
      await store.close();
      try {
        Directory(dir).deleteSync(recursive: true);
      } catch (_) {}
    });
  });

  /// Fill in the two passphrase fields, which gate both buttons.
  Future<void> enterPassphrase(WidgetTester tester) async {
    final Finder fields = find.byType(TextField);
    await tester.enterText(fields.at(0), kPass);
    await tester.enterText(fields.at(1), kPass);
    await tester.pump();
  }

  testWidgets('with no writer, the screen says so and writes nothing', (tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);

    await tester.pumpWidget(harness(BackupScreen(state: state)));
    await tester.pump();
    await enterPassphrase(tester);

    await tester.tap(find.text('Back up to a file'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final List<String> text = drawnText(tester);
    // The sentence is not pinned: this is the branch both the "not wired yet" build
    // and the finished one have to keep, and only its meaning is the contract — the
    // screen says this build has no picker, and claims nothing was saved.
    expect(
      text.any((String s) =>
          s.contains('does not have') ||
          s.contains('no file chooser') ||
          s.contains('Nothing was written')),
      isTrue,
      reason: 'the fallback message survives: ${text.join(' | ')}',
    );
    // Nothing pretended to be saved.
    expect(text.any((String s) => s.startsWith('Saved ')), isFalse);
  });

  testWidgets('a writer returning a name shows "Saved <name>"', (tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    String? sawSuggested;
    Uint8List? sawBytes;
    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);

    await tester.pumpWidget(harness(BackupScreen(
      state: state,
      writer: (String suggestedName, Uint8List bytes) async {
        sawSuggested = suggestedName;
        sawBytes = bytes;
        return 'smsgrid-backup-20261211.sgrid';
      },
    )));
    await tester.pump();
    await enterPassphrase(tester);

    await tester.tap(find.text('Back up to a file'));
    // The real export runs PBKDF2, which never finishes inside a fake-async zone;
    // hand control to the event loop a few times, the dance render_screens.dart
    // uses for the same reason.
    for (int i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (drawnText(tester).any((String s) => s.startsWith('Saved '))) break;
    }

    final List<String> text = drawnText(tester);
    expect(
      text.any((String s) => s.startsWith('Saved smsgrid-backup-20261211.sgrid')),
      isTrue,
      reason: 'the saved branch names the file: ${text.join(' | ')}',
    );
    expect(sawSuggested, endsWith('.sgrid'),
        reason: 'the picker was offered a .sgrid name, which is what the file is');
    expect(sawBytes, isNotNull);
    expect(sawBytes!.length, greaterThan(26),
        reason: 'a sealed backup has a header and a tag before it can be empty');
    // The bytes really are the encrypted container, not the database.
    expect(String.fromCharCodes(sawBytes!.take(4)), 'SMSG');
  });

  testWidgets('a writer returning null shows "Cancelled. Nothing was written."',
      (tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);

    await tester.pumpWidget(harness(BackupScreen(
      state: state,
      writer: (String suggestedName, Uint8List bytes) async => null,
    )));
    await tester.pump();
    await enterPassphrase(tester);

    await tester.tap(find.text('Back up to a file'));
    for (int i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (drawnText(tester).any((String s) => s.startsWith('Cancelled'))) break;
    }

    final List<String> text = drawnText(tester);
    expect(
      text.any((String s) => s.contains('Cancelled. Nothing was written.')),
      isTrue,
      reason: 'a cancelled picker is not an error: ${text.join(' | ')}',
    );
    // And it must not be dressed up as a failure.
    expect(text.any((String s) => s.contains('Could not write')), isFalse);
  });

  testWidgets('a picker failure carries its own sentence, not a type name',
      (tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);

    await tester.pumpWidget(harness(BackupScreen(
      state: state,
      writer: (String suggestedName, Uint8List bytes) async =>
          throw PlatformException(
            code: 'not_writable',
            message: 'That location does not accept files. Nothing was saved.',
          ),
    )));
    await tester.pump();
    await enterPassphrase(tester);

    await tester.tap(find.text('Back up to a file'));
    for (int i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      if (drawnText(tester).any((String s) => s.contains('does not accept'))) break;
    }

    final List<String> text = drawnText(tester);
    expect(
      text.any((String s) => s.contains('does not accept files')),
      isTrue,
      reason: 'the message the platform wrote is what the owner reads: '
          '${text.join(' | ')}',
    );
  });

  // ---------------------------------------------------------------------------
  // The bridge methods themselves.
  // ---------------------------------------------------------------------------
  group('SmsBridge.saveFile and openFile', () {
    const MethodChannel channel = MethodChannel('app.smsgrid/sms');
    late List<MethodCall> calls;

    void mock(Future<Object?> Function(MethodCall) handler) {
      calls = <MethodCall>[];
      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (MethodCall call) {
        calls.add(call);
        return handler(call);
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }

    test('saveFile sends the suggested name and the bytes, and returns the name',
        () async {
      mock((MethodCall call) async => 'chosen.sgrid');
      final SmsBridge bridge = SmsBridge(channel: channel);
      final Uint8List bytes = Uint8List.fromList(<int>[1, 2, 3, 4]);

      final String? name = await bridge.saveFile('smsgrid-backup-20261211.sgrid', bytes);

      expect(name, 'chosen.sgrid');
      expect(calls.single.method, 'saveFile');
      final Map<Object?, Object?> args = calls.single.arguments as Map<Object?, Object?>;
      expect(args['suggestedName'], 'smsgrid-backup-20261211.sgrid');
      expect(args['bytes'], bytes);
    });

    test('saveFile returns null for a cancelled picker', () async {
      mock((MethodCall call) async => null);
      final SmsBridge bridge = SmsBridge(channel: channel);
      expect(await bridge.saveFile('x.sgrid', Uint8List(0)), isNull);
    });

    test('saveFile turns a platform error into a sentence', () async {
      mock((MethodCall call) async => throw PlatformException(
            code: 'write_failed',
            message: 'The file could not be written. Nothing was saved.',
          ));
      final SmsBridge bridge = SmsBridge(channel: channel);
      await expectLater(
        bridge.saveFile('x.sgrid', Uint8List(0)),
        throwsA(isA<PlatformException>().having(
          (PlatformException e) => e.message ?? '',
          'message',
          contains('could not be written'),
        )),
      );
    });

    test('openFile decodes the map the platform sends', () async {
      final Uint8List payload = Uint8List.fromList(<int>[83, 77, 83, 71, 1]);
      mock((MethodCall call) async => <Object?, Object?>{
            'name': 'picked.sgrid',
            'bytes': payload,
          });
      final SmsBridge bridge = SmsBridge(channel: channel);

      final ({String name, Uint8List bytes})? picked = await bridge.openFile();

      expect(picked, isNotNull);
      expect(picked!.name, 'picked.sgrid');
      expect(picked.bytes, payload);
      expect(calls.single.method, 'openFile');
      expect(calls.single.arguments, isNull);
    });

    test('openFile returns null for a cancelled picker', () async {
      mock((MethodCall call) async => null);
      final SmsBridge bridge = SmsBridge(channel: channel);
      expect(await bridge.openFile(), isNull);
    });

    test('openFile keeps the size-cap message the platform wrote', () async {
      mock((MethodCall call) async => throw PlatformException(
            code: 'too_large',
            message: 'That file is 400 MB. A backup must be under 64 MB to open here.',
          ));
      final SmsBridge bridge = SmsBridge(channel: channel);
      await expectLater(
        bridge.openFile(),
        throwsA(isA<PlatformException>().having(
          (PlatformException e) => e.message ?? '',
          'message',
          allOf(contains('400 MB'), contains('64 MB')),
        )),
      );
    });

    test('openFile refuses a payload that lost its bytes rather than half restoring',
        () async {
      mock((MethodCall call) async => <Object?, Object?>{'name': 'bad.sgrid'});
      final SmsBridge bridge = SmsBridge(channel: channel);
      await expectLater(
        bridge.openFile(),
        throwsA(isA<PlatformException>()),
      );
    });
  });

  // A sanity check that the passphrase constant the tests use is a legal one, so a
  // future change to the minimum does not leave these tests silently skipping the
  // export branch.
  test('the test passphrase clears the codec minimum', () {
    expect(kPass.length, greaterThanOrEqualTo(kMinPassphraseLength));
  });
}
