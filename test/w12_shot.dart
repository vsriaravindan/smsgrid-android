/// Evidence, not a test: render the Money screen on round six's two-account shape.
///
/// Not `*_test.dart` on purpose, so `flutter test` does not run it. Run with
/// `flutter test test/w12_shot.dart --update-goldens`, then open
/// `test/goldens/w12-two-accounts-390.png` and read the numbers on the card.
///
/// Round five's verdict rendered this shape and read "hero −₹6,000, Paid to cards
/// ₹6,000" while ₹12,000 had left two accounts. The arithmetic was wrong in the fold;
/// the screen was right about the numbers the fold gave it.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/money_screen.dart';

import 'render_screens.dart' as render;

int h(num n) => (n * 3600000).round();

/// Two banks, both printing ₹44,000 after a ₹6,000 payment to the same card.
Future<AppState> seedTwoAccounts() async {
  final String dir = Directory.systemTemp.createTempSync('w12shot').path;
  final Store store = await Store.open(path: '$dir/db.sqlite');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int now = DateTime.now().millisecondsSinceEpoch;
  await store.ingest(
    externalId: 'bill',
    sender: 'AD-ICICIB',
    body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
        'Due date 25-12-2026.',
    receivedAt: now - 86400000,
    engine: engine,
  );
  await store.ingest(
    externalId: 'd1',
    sender: 'VM-ICICIB',
    body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
        'Avl Bal INR 44,000.',
    receivedAt: now - h(5),
    engine: engine,
  );
  await store.ingest(
    externalId: 'd2',
    sender: 'VM-ICICIB',
    body: 'Rs 6,000.00 debited from A/c XX9999 towards ICICI Credit Card payment. '
        'Avl Bal INR 44,000.',
    receivedAt: now - h(4),
    engine: engine,
  );
  return AppState(store: store, engine: engine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('two accounts shot', (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(seedTwoAccounts))!;
    final Map<String, Object?> summary = (await tester.runAsync(
      () => state.store.ledgerSummary(),
    ))!;
    // ignore: avoid_print
    print('W12 SHOT hero=${summary['cash_net']} tile=${summary['card_payments']} '
        'count=${summary['count']}');

    await tester.pumpWidget(
      render.wrap(
        Builder(builder: (BuildContext _) => MoneyScreen(state: state)),
        Skin.darkSkin,
      ),
    );
    for (int i = 0; i < 10; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump(const Duration(milliseconds: 90));
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/w12-two-accounts-390.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
