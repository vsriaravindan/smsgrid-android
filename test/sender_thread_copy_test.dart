/// Sender conversation ("all messages from this sender"): every bubble must be
/// copyable, both by its copy button and by long-press, and copying must not
/// navigate away from the conversation.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('copy button and long-press copy a bubble without leaving the thread',
      (WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final List<String> copied = <String>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform,
            (MethodCall call) async {
      if (call.method == 'Clipboard.setData') {
        final Object? args = call.arguments;
        if (args is Map) copied.add('${args['text'] ?? ''}');
      }
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance
        .defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    late AppState state;
    await tester.runAsync(() async {
      final Store store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int base = DateTime.now().millisecondsSinceEpoch - 2 * 3600000;
      await store.ingest(
        externalId: 'in_1',
        sender: 'VM-HDFCBK',
        body: 'Card used for ₹249 at SWIGGY.',
        receivedAt: base,
        read: true,
        engine: engine,
      );
      await store.ingest(
        externalId: 'out_1',
        sender: 'VM-HDFCBK',
        body: 'yes, paid it yesterday',
        receivedAt: base + 60000,
        direction: 'out',
        read: true,
        engine: engine,
      );
      state = AppState(store: store, engine: engine);
    });
    addTearDown(() => tester.runAsync(() async => state.dispose()));

    await tester.pumpWidget(MaterialApp(
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(
        skin: Skin.darkSkin,
        child: Aurora(
          child: SenderThreadScreen(state: state, address: 'VM-HDFCBK'),
        ),
      ),
    ));
    await _settle(tester, frames: 8);

    expect(find.byType(SenderBubble), findsNWidgets(2));
    expect(find.byTooltip('Copy message'), findsNWidgets(2));

    // Copy button on the incoming bubble.
    await tester.tap(find.byTooltip('Copy message').first);
    await tester.pump();
    expect(copied, contains('Card used for ₹249 at SWIGGY.'));
    expect(find.text('Message copied'), findsOneWidget);
    expect(find.byType(MessageDetailScreen), findsNothing,
        reason: 'copying must not open the message detail');
    expect(find.byType(SenderThreadScreen), findsOneWidget);

    // Long-press on the outgoing bubble.
    copied.clear();
    await tester.longPress(find.text('yes, paid it yesterday'));
    await tester.pump();
    expect(copied, contains('yes, paid it yesterday'));
    expect(find.byType(MessageDetailScreen), findsNothing);
  });
}
