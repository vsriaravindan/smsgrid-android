/// The backup screen's two halves, with a fake picker.
///
/// What is under test here is the screen's own behaviour, not the SAF round-trip
/// (that needs a phone and cannot be exercised on this machine). The seam is the
/// same one the platform layer uses: a `BackupWriter` and a `BackupReader`. A
/// fake that hands back real container bytes proves the whole import path —
/// decrypt, count, confirm, replace — end to end against a real SQLite database.
///
/// The three cases that matter most:
///
///  * a restore REPLACES this phone's data, so the counts must be on screen and
///    nothing may be written before the confirm tap;
///  * a wrong passphrase says "That passphrase does not open this file", never a
///    raw exception type;
///  * a screen built without a picker keeps its honest "this build does not have
///    it" message rather than pretending to save.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/settings_screen.dart';

import 'render_screens.dart' as render;

const String _goodPass = 'correct horse battery';

/// Real I/O does not complete inside a `testWidgets` fake-async zone, so hand
/// control back to the event loop the way `render_screens.dart` does, then pump.
/// Never `pumpAndSettle`: the screen's progress spinner never settles.
Future<void> settle(WidgetTester tester, {int rounds = 12}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// Every string the screen actually draws.
List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

/// A file made by a real store, so the bytes a fake reader returns are genuine.
Future<Uint8List> makeBackup(String dirPath) async {
  final Store a = await Store.open(path: '$dirPath/a.db');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int now = DateTime.now().millisecondsSinceEpoch;
  await a.ingest(
    externalId: 'sms_1',
    sender: 'VM-HDFCBK',
    body: 'Rs 2,499.00 debited from A/c XX4321 at AMAZON. Avl Bal INR 42,000.',
    receivedAt: now - 86400000,
    engine: engine,
  );
  await a.ingest(
    externalId: 'sms_2',
    sender: 'VM-ICICIB',
    body: 'Rs 900.00 debited from A/c XX4321 at CAFE. Avl Bal INR 41,100.',
    receivedAt: now - 3600000,
    engine: engine,
  );
  await a.ingest(
    externalId: 'sms_3',
    sender: 'VM-OTP',
    body: 'Your HDFC net banking OTP is 482913. Valid for 10 minutes. Do not share.',
    receivedAt: now - 60000,
    engine: engine,
  );
  final Uint8List bytes = await a.exportBackup(_goodPass, iterations: 1000);
  await a.close();
  return bytes;
}

/// The phone the restore lands on: one message the file does not hold.
Future<AppState> phoneWithOneMessage(String dirPath) async {
  final Store b = await Store.open(path: '$dirPath/b.db');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  await b.ingest(
    externalId: 'sms_only_here',
    sender: 'VM-LOCAL',
    body: 'Rs 75.00 debited from A/c XX4321 at CHAI STALL. Avl Bal INR 900.',
    receivedAt: DateTime.now().millisecondsSinceEpoch - 120000,
    engine: engine,
  );
  final AppState state = AppState(store: b, engine: engine);
  state.phase = AppPhase.ready;
  state.localCount = await b.messageCount();
  return state;
}

/// A tall phone so the whole column lays out and nothing has to be scrolled to
/// be found. The goldens use 390x844; this is only about the test seeing all of
/// it at once.
void phoneSize(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  late Directory dir;
  late Uint8List file;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sgrid_bs');
    addTearDown(() => dir.delete(recursive: true));
    file = await makeBackup(dir.path);
  });

  Future<void> mount(
    WidgetTester tester,
    AppState state, {
    BackupWriter? writer,
    BackupReader? reader,
  }) async {
    phoneSize(tester);
    await tester.pumpWidget(
      render.wrap(
        Builder(
          builder: (BuildContext _) => BackupScreen(
            state: state,
            writer: writer,
            reader: reader,
          ),
        ),
        Skin.darkSkin,
      ),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }

  Future<void> typePassphrase(WidgetTester tester, String value) async {
    final Finder fields = find.byType(TextField);
    await tester.enterText(fields.at(0), value);
    await tester.enterText(fields.at(1), value);
    await tester.pump();
  }

  // -------------------------------------------------------------------------
  // The honest fallback, for a build with no picker wired
  // -------------------------------------------------------------------------

  testWidgets('without a writer, saving says so instead of pretending', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(tester, state);
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Back up to a file'));
    await tester.pump();

    expect(find.textContaining('which this build does not have'), findsOneWidget);
    expect(find.textContaining('Saved '), findsNothing);
  });

  testWidgets('without a reader, restoring says so', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(tester, state);
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Restore from a file'));
    await tester.pump();

    expect(find.textContaining('which this build does not have'), findsOneWidget);
  });

  // -------------------------------------------------------------------------
  // Export branches
  // -------------------------------------------------------------------------

  testWidgets('a saved file names itself and repeats the warning', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    String? written;
    await mount(
      tester,
      state,
      writer: (String name, Uint8List bytes) async {
        written = name;
        return name;
      },
    );
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Back up to a file'));
    await settle(tester);

    expect(written, endsWith('.sgrid'));
    expect(find.textContaining('Saved '), findsOneWidget);
    expect(find.textContaining('Keep it somewhere you can reach'), findsOneWidget);
  });

  testWidgets('a cancelled save writes nothing and says so', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(tester, state, writer: (String name, Uint8List bytes) async => null);
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Back up to a file'));
    await settle(tester);

    expect(find.text('Cancelled. Nothing was written.'), findsOneWidget);
  });

  // -------------------------------------------------------------------------
  // Import: confirmation, wrong passphrase, success
  // -------------------------------------------------------------------------

  testWidgets('the only-copy warning is on the screen before anything is picked', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(tester, state);

    expect(
      find.textContaining('That file is the only copy'),
      findsOneWidget,
    );
  });

  testWidgets('a picked file shows its counts and writes nothing until confirmed', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(
      tester,
      state,
      reader: () async => (name: 'smsgrid-backup-20261210.sgrid', bytes: file),
    );
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Restore from a file'));
    await settle(tester);

    // The confirmation: what the file holds, in plain counts.
    // The section header is drawn upper-cased by SectionHeader.
    expect(find.text('READY TO REPLACE THIS PHONE'), findsOneWidget);
    expect(find.textContaining('3 messages'), findsOneWidget);
    expect(find.textContaining('Restoring replaces everything on this phone'), findsOneWidget);
    expect(find.textContaining('smsgrid-backup-20261210.sgrid'), findsOneWidget);

    // Nothing was written: the phone still has its own single message.
    final int before = (await tester.runAsync(() => state.store.messageCount()))!;
    expect(before, 1, reason: 'a preview must not touch the database');

    // The button says what it does to the whole device, not just the messages.
    expect(find.text('Replace everything'), findsOneWidget);
  });

  testWidgets('a wrong passphrase says so in words, and changes nothing', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(
      tester,
      state,
      reader: () async => (name: 'smsgrid-backup-20261210.sgrid', bytes: file),
    );
    await typePassphrase(tester, 'this is not the one');

    await tester.tap(find.text('Restore from a file'));
    await settle(tester);

    expect(
      find.textContaining('That passphrase does not open this file'),
      findsOneWidget,
    );
    // No crypto vocabulary and no exception class on screen.
    final String all = drawnText(tester).join(' ');
    expect(all, isNot(contains('BackupBadPassphrase')));
    expect(all, isNot(contains('SecretBox')));
    expect(find.text('READY TO REPLACE THIS PHONE'), findsNothing);

    final int after = (await tester.runAsync(() => state.store.messageCount()))!;
    expect(after, 1, reason: 'a bad passphrase must not touch the database');
  });

  testWidgets('confirming replaces this phone with the file and reports what landed', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(
      tester,
      state,
      reader: () async => (name: 'smsgrid-backup-20261210.sgrid', bytes: file),
    );
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Restore from a file'));
    await settle(tester);

    await tester.tap(find.text('Replace everything'));
    await settle(tester);

    expect(find.textContaining('Restored 3 messages'), findsOneWidget);
    expect(find.text('READY TO REPLACE THIS PHONE'), findsNothing);

    // The replacement really happened: the file's three messages are here and
    // the phone's own message, which the file did not hold, is gone.
    final List<Map<String, Object?>> rows =
        (await tester.runAsync(() => state.store.messages()))!;
    expect(rows.length, 3, reason: 'a restore replaces rather than merges');
    expect(
      rows.map((Map<String, Object?> r) => r['body']).join(' '),
      isNot(contains('CHAI STALL')),
    );
    // The shell's counters are refreshed with the new data rather than left
    // describing the rows the restore just deleted.
    expect(state.localCount, 3);
  });

  testWidgets('the picker\'s own refusal reaches the owner verbatim', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(
      tester,
      state,
      reader: () async => throw PlatformException(
        code: 'too_large',
        message: 'That file is 92.4 MB. This phone can read files up to 64 MB.',
      ),
    );
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Restore from a file'));
    await settle(tester);

    // The 64 MB cap is the case this exists for: the native side has the number,
    // the screen must not replace it with "Could not open that file".
    expect(find.textContaining('up to 64 MB'), findsOneWidget);
    expect(find.textContaining('Could not open'), findsNothing);
  });

  // -------------------------------------------------------------------------
  // The real path: Settings is where a person reaches this screen
  // -------------------------------------------------------------------------

  testWidgets('Settings opens the backup screen with the real picker attached', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    phoneSize(tester);
    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => SettingsScreen(state: state)),
        Skin.darkSkin,
      ),
    );
    await settle(tester, rounds: 8);

    await tester.tap(find.text('Back up and restore'));
    await settle(tester, rounds: 8);

    final BackupScreen screen = tester.widget<BackupScreen>(find.byType(BackupScreen));
    // This is the "the screen no longer claims the picker is missing" check: the
    // only way it can still say that is a null writer or reader, which Settings
    // must never pass.
    expect(screen.writer, isNotNull, reason: 'Settings must pass the real writer');
    expect(screen.reader, isNotNull, reason: 'Settings must pass the real reader');
  });

  testWidgets('a cancelled picker reads as cancelled, not as a failure', (
    WidgetTester tester,
  ) async {
    final AppState state = (await tester.runAsync(() => phoneWithOneMessage(dir.path)))!;
    await mount(tester, state, reader: () async => null);
    await typePassphrase(tester, _goodPass);

    await tester.tap(find.text('Restore from a file'));
    await settle(tester);

    expect(find.text('Cancelled. Nothing was read.'), findsOneWidget);
    expect(find.textContaining('Could not open'), findsNothing);
  });
}
