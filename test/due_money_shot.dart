/// Evidence renders for the three Due/Money layout changes.
///
/// Deliberately not a `*_test.dart` file, following `w13_shot.dart`: `flutter
/// test` does not run renderers, so these do not slow the suite down. Run by
/// hand and then LOOK at the PNGs:
///
///     flutter test test/due_money_shot.dart --update-goldens
///
/// What each one is for:
///   due-current-390   the front of the Due page: only what is still ahead
///   due-overdue-390   the Overdue strip, reached by tapping its pill
///   due-opened-390    a reminder row opened to the message it came from
///   money-1440        the money column with the cards beside it
library;

// ignore_for_file: deprecated_member_use

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/money_screen.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';

import 'render_screens.dart' as render;

const Size kPhone = Size(390, 844);
const Size kDesktop = Size(1440, 900);

/// Real I/O never completes inside a testWidgets fake-async zone, so every
/// screen's initState future needs the real event loop handed back to it.
Future<void> settleIo(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> shoot(
  WidgetTester tester,
  String name,
  Size size,
  Widget screen, {
  Future<void> Function(WidgetTester)? then,
  Finder? subject,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(render.wrap(screen, Skin.darkSkin));
  await settleIo(tester);
  if (then != null) {
    await then(tester);
    await settleIo(tester, frames: 4);
  }
  await expectLater(
    subject ?? find.byType(MaterialApp),
    matchesGoldenFile('goldens/$name.png'),
  );
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('Due, the Current strip', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'due-current-390', kPhone, RemindersScreen(state: state));
  });

  testWidgets('Due, the Overdue strip', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'due-overdue-390', kPhone, RemindersScreen(state: state),
        then: (WidgetTester t) async {
      await t.tap(find.text('Overdue'));
    });
  });

  testWidgets('a reminder row opened to its message', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'due-opened-390', kPhone, RemindersScreen(state: state),
        then: (WidgetTester t) async {
      // A bill, not the first row: the first row is a flight with no amount, and
      // the point of this shot is that the opened message is the right one.
      await t.tap(find.textContaining('payment — ₹').first);
    });
  });

  testWidgets('Money with the cards beside the money column', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'money-1440', kDesktop, MoneyScreen(state: state));
  });

  testWidgets('Money on a phone, tall: the cards stay a section in the list',
      (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'money-390-tall', const Size(390, 2000),
        MoneyScreen(state: state));
  });
}
