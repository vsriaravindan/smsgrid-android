/// Evidence, not a test: render the Cards screen on the owner's REAL backup, so the
/// tile list can be read rather than only queried.
///
/// Not `*_test.dart` on purpose, so `flutter test` does not run it. Run with
/// `flutter test test/d4_cards_shot.dart --update-goldens`, then open
/// `test/goldens/d4-cards-real-backup.png` and read the tiles.
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/design.dart';

import 'render_screens.dart' as render;

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

Future<AppState> seedBackup() async {
  final String dir = Directory.systemTemp.createTempSync('d4shot').path;
  final Store store = await Store.open(path: '$dir/db.sqlite');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final Map<String, dynamic> payload =
      jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
  await store.restorePayload(payload, replaceAll: true);
  return AppState(store: store, engine: engine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('cards on the real backup', (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(seedBackup))!;
    final List<Map<String, Object?>> cycles =
        (await tester.runAsync(() => state.store.cardCycles()))!;
    for (final Map<String, Object?> r in cycles) {
      // ignore: avoid_print
      print('D4SHOT ${r['issuer']}|${r['last4']} ${r['cycle_key']} '
          'due=${r['due_amount']} paid=${r['paid']} out=${r['outstanding']}');
    }

    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => CardsScreen(state: state)),
        Skin.darkSkin,
      ),
    );
    for (int i = 0; i < 12; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 40)),
      );
      await tester.pump(const Duration(milliseconds: 90));
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/d4-cards-real-backup.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
