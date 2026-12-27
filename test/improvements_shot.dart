/// Evidence renders for the 1.10.0 UI additions. Not a `*_test.dart`, so
/// `flutter test` does not run it. Render and LOOK at the PNGs:
///
///     flutter test test/improvements_shot.dart --update-goldens
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/daily_spend_screen.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/messages_export_screen.dart';
import 'package:smsgrid/src/ui/money_screen.dart';
import 'package:smsgrid/src/data/sms_export.dart';

import 'render_screens.dart' as render;

const Size kPhone = Size(390, 844);

Future<void> settleIo(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> shoot(
  WidgetTester tester,
  String name,
  Widget screen, {
  Future<void> Function(WidgetTester)? then,
}) async {
  tester.view.physicalSize = kPhone;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(render.wrap(screen, Skin.darkSkin));
  await settleIo(tester);
  if (then != null) {
    await then(tester);
    await settleIo(tester, frames: 5);
  }
  await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/$name.png'));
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

  testWidgets('transaction edit sheet from Money', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'edit-sheet-390', MoneyScreen(state: state),
        then: (WidgetTester t) async {
      // The movements list is far down a lazy ListView; scroll until built.
      for (int i = 0; i < 12; i++) {
        if (find.byTooltip('Edit transaction').evaluate().isNotEmpty) break;
        await t.drag(find.byType(ListView).first, const Offset(0, -500));
        await settleIo(t, frames: 3);
      }
      await t.tap(find.byTooltip('Edit transaction').first);
    });
  });

  testWidgets('unmatched repayments list', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await tester.runAsync(() async {
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int cardId = await state.store.db.insert('cards', <String, Object?>{
        'issuer': 'icici', 'last4': null, 'created_at': now,
      });
      await state.store.db.insert('card_payments', <String, Object?>{
        'card_id': cardId, 'cycle_key': '2026-12', 'amount': 5000.0,
        'paid_at': now, 'source': 'bank', 'dedupe_key': 'shot1',
        'message_id': null, 'cash_at': now, 'cash_message_id': null,
        'movement_id': 'mv_shot', 'manual': 0,
      });
      await state.store.db.insert('cards', <String, Object?>{
        'issuer': 'icici', 'last4': '9999', 'created_at': now,
      });
    });
    await shoot(tester, 'unmatched-390', UnattributedPaymentsScreen(state: state));
  });

  testWidgets('backup screen with last-backup age and strength', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    state.lastBackupAt =
        DateTime.now().subtract(const Duration(days: 20)).millisecondsSinceEpoch;
    await shoot(tester, 'backup-390', BackupScreen(state: state),
        then: (WidgetTester t) async {
      await t.enterText(find.byType(TextField).first, 'correct horse battery staple!');
      await t.pump(const Duration(milliseconds: 100));
    });
  });

  testWidgets('daily spend this year', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'spend-year-390', DailySpendScreen(state: state),
        then: (WidgetTester t) async {
      await t.tap(find.textContaining('This year'));
    });
  });

  testWidgets('inbox filter sheet', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    await shoot(tester, 'filters-390', InboxScreen(state: state),
        then: (WidgetTester t) async {
      await t.tap(find.byTooltip('Search'));
      await settleIo(t, frames: 3);
      await t.tap(find.byTooltip('Filters'));
    });
  });

  testWidgets('messages export screen with import preview', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(render.seed))!;
    final List<ExportedSms> incoming = <ExportedSms>[
      const ExportedSms(
        sender: 'VM-HDFCBK',
        body: 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
        receivedAt: 1798300000000,
        direction: 'in',
        read: true,
        starred: true,
        sim: 'SIM 1',
        category: 'transaction',
      ),
      const ExportedSms(
        sender: '+919845012345',
        body: 'Dinner at 8?',
        receivedAt: 1798303600000,
        direction: 'out',
      ),
    ];
    final Uint8List bytes =
        Uint8List.fromList(utf8.encode(encodeSmsJson(incoming)));
    await shoot(tester, 'messages-export-390',
        MessagesExportScreen(
          state: state,
          writer: (String name, Uint8List b) async => name,
          reader: () async => (name: 'my-sms.json', bytes: bytes),
        ), then: (WidgetTester t) async {
      await t.tap(find.text('Import messages from a file'));
    });
  });
}
