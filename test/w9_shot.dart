/// Evidence, not a test: render the Money screen on the W9 shape and look at it.
///
/// Not `*_test.dart` on purpose, so `flutter test` does not run it. Run with
/// `flutter test test/w9_shot.dart`, then open `test/goldens/w9-confirm-first-390.png`.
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

Future<AppState> seedConfirmFirst() async {
  final String dir = Directory.systemTemp.createTempSync('w9shot').path;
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
  // The ordinary morning order: the issuer's batch at 08:00, the debits after.
  await store.ingest(
    externalId: 'confirm',
    sender: 'AD-ICICIB',
    body: 'Payment of Rs 6,000.00 received on your ICICI Credit Card XX5005. '
        'Thank you.',
    receivedAt: now - h(6),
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
    body: 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
        'Avl Bal INR 38,000.',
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

  testWidgets('w9 shot', (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(seedConfirmFirst))!;
    final Map<String, Object?> summary = (await tester.runAsync(
      () => state.store.ledgerSummary(),
    ))!;
    // ignore: avoid_print
    print('W9 SHOT hero=${summary['cash_net']} tile=${summary['card_payments']}');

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
      matchesGoldenFile('goldens/w9-confirm-first-390.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
