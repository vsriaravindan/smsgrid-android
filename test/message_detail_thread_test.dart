/// Message detail: "View all from" the sender opens the whole conversation,
/// from both the visible row and the overflow menu.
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
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';

import 'render_screens.dart' as render;

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<(AppState, Map<String, Object?>)> _seed(WidgetTester tester) async {
  final (AppState, Map<String, Object?>) out =
      (await tester.runAsync(() async {
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_detail_thread_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/t.db');
    final int now = DateTime.now().millisecondsSinceEpoch;
    Future<void> send(String id, String sender, String body, int agoMin) =>
        store.ingest(
          externalId: id,
          sender: sender,
          body: body,
          receivedAt: now - agoMin * 60000,
          engine: engine,
        );
    await send('e1', 'VA-EQUITAS-S',
        'Equitas Small Finance Bank: Never share your UPI PIN, ATM PIN or OTP.', 1);
    await send('e2', 'VA-EQUITAS-S',
        'Rs 250.00 debited from A/c XX1234 at SWIGGY. Avl Bal INR 5,000.00.', 120);
    await send('e3', 'VA-EQUITAS-S',
        'Rs 1,000.00 credited to A/c XX1234. Avl Bal INR 5,250.00.', 600);
    await send('h1', 'VM-HDFCBK',
        'Rs 99.00 debited from A/c XX9999 at NETFLIX. Avl Bal INR 1,000.00.', 300);
    final AppState state = AppState(store: store, engine: engine);
    state.phase = AppPhase.ready;
    state.localCount = await store.messageCount();
    state.unreadCount = await store.unreadCount();
    final List<Map<String, Object?>> rows = await store.messages(limit: 20);
    final Map<String, Object?> first = rows.firstWhere(
      (Map<String, Object?> r) => r['external_id'] == 'e1',
    );
    return (state, first);
  }))!;
  addTearDown(() => tester.runAsync(() async => out.$1.dispose()));
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('detail screen has a visible View all from <sender> row that opens the thread',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (AppState state, Map<String, Object?> message) = await _seed(tester);

    await tester.pumpWidget(render.wrap(
      MessageDetailScreen(state: state, message: message),
      Skin.darkSkin,
    ));
    await _settle(tester);

    expect(find.text('View all from Va-equitas-s'), findsOneWidget);
    expect(find.text('3 messages in this conversation'), findsOneWidget);

    await tester.tap(find.text('View all from Va-equitas-s'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await _settle(tester, frames: 6);

    expect(find.byType(SenderThreadScreen), findsOneWidget);
    // All three messages from this sender are in the conversation; the other
    // sender's SMS is not.
    expect(find.textContaining('Never share your UPI PIN'), findsWidgets);
    expect(find.textContaining('Rs 250.00 debited'), findsWidgets);
    expect(find.textContaining('Rs 1,000.00 credited'), findsWidgets);
    expect(find.textContaining('NETFLIX'), findsNothing);
  });

  testWidgets('the overflow menu also offers All messages from <sender>',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (AppState state, Map<String, Object?> message) = await _seed(tester);

    await tester.pumpWidget(render.wrap(
      MessageDetailScreen(state: state, message: message),
      Skin.darkSkin,
    ));
    await _settle(tester);

    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('All messages from Va-equitas-s'), findsWidgets);

    await tester.tap(find.text('All messages from Va-equitas-s').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await _settle(tester, frames: 6);

    expect(find.byType(SenderThreadScreen), findsOneWidget);
    expect(find.textContaining('Rs 250.00 debited'), findsWidgets);
  });
}
