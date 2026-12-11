/// Round-seven evidence: the Money screen for QA's late-confirmation shape.
///
/// Not a `_test.dart` file on purpose — `flutter test` does not run renderers. Run it
/// by hand to write `test/goldens/w13-late-confirm-390.png`, then LOOK at it:
///
///     flutter test test/w13_shot.dart --update-goldens
///
/// The seeded shape is exactly the one QA photographed on e353f18: one ₹6,000 payment
/// whose bank debit printed "Avl Bal 44,000" at T and whose issuer confirmation arrived
/// at T+25h, against a ₹20,000 bill. On e353f18 the screen read hero −₹6,000, "Paid to
/// cards" ₹12,000 and the card ₹8,000 due; the truth is ₹6,000 paid and ₹14,000 due.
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

import 'render_screens.dart' show loadFonts, wrap;

const int kDay = 86400000;
int h(num n) => (n * 3600000).round();

/// 8 December 2026, 08:00 UTC — the issuer's morning batch.
const int kMorning = 1796630400000;

Future<AppState> seedLateConfirmation() async {
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final Store store = await Store.open(path: inMemoryDatabasePath);
  final int billAt = kMorning - kDay;
  Future<void> send(String id, String sender, String body, int at) => store.ingest(
        externalId: id,
        sender: sender,
        body: body,
        receivedAt: at,
        engine: engine,
      );

  await send('bill', 'AD-ICICIB',
      'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
      'Due date 25-12-2026.', billAt);
  // The bank's debit, at T.
  await send('debit', 'VM-ICICIB',
      'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
      'Avl Bal INR 44,000.', kMorning);
  // The issuer's confirmation, 25 hours later — one movement, since the debit printed
  // the balance and the confirmation names the card those two facts identify.
  await send('confirm', 'AD-ICICIB',
      'Payment of Rs 6,000 received on your ICICI Credit Card XX5005. Thank you.',
      kMorning + h(25));

  final AppState state = AppState(store: store, engine: engine);
  state.phase = AppPhase.ready;
  state.localCount = await store.messageCount();
  state.unreadCount = await store.unreadCount();
  state.deviceCount = state.localCount;
  state.synced = true;
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  testWidgets('Money screen, one 6,000 payment confirmed 25 hours late',
      (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seedLateConfirmation))!;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      wrap(Builder(builder: (BuildContext _) => MoneyScreen(state: state)), Skin.darkSkin),
    );
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 80));
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/w13-late-confirm-390.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
