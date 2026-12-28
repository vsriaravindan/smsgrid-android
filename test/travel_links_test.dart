/// Travel banner → message → links, and opening a link copies the PNR first.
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

String _dateIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day}-${months[d.month - 1]}-${d.year}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('tapping the travel banner opens the message with its links',
      (WidgetTester tester) async {
    late AppState state;
    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('travel_banner');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/t.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      await store.ingest(
        externalId: 'irctc_booking',
        sender: 'JM-IRCTCI-S',
        body: 'PNR:5013063932,TRN:16866,DOJ:${_dateIn(1)},Class:SL. '
            'PNR 5013063932 Confirmed. Train 16866, Coach S11, Seat 31. '
            'Check live status: https://www.irctc.co.in/nget/train-search.',
        receivedAt: DateTime.now().millisecondsSinceEpoch,
        engine: engine,
      );
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
      ),
    );
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 60));
    }

    expect(find.text('View SMS'), findsOneWidget);
    expect(find.textContaining('Open IRCTC'), findsNothing,
        reason: 'the banner must not jump straight to an external link');

    await tester.tap(find.text('View SMS'));
    await tester.pumpAndSettle();

    expect(find.text('LINKS IN THIS MESSAGE'), findsOneWidget);
    expect(find.text('irctc.co.in'), findsOneWidget);
    expect(find.text('Opening copies PNR 5013063932'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Open'), findsOneWidget);
  });

  testWidgets('opening a link copies the PNR to the clipboard first',
      (WidgetTester tester) async {
    late AppState state;
    String? copied;
    final List<MethodCall> platformCalls = <MethodCall>[];

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        platformCalls.add(call);
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('travel_link');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/t.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: MessageDetailScreen(
            state: state,
            message: <String, Object?>{
              'id': 1,
              'sender': 'JM-IRCTCI-S',
              'body': 'PNR:5013063932,TRN:16866,DOJ:29-12-2026. '
                  'Check status https://www.irctc.co.in/nget/train-search.',
              'received_at': DateTime.now().millisecondsSinceEpoch,
              'category': 'order',
              'starred': 0,
              'read': 1,
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('LINKS IN THIS MESSAGE'), findsOneWidget);
    expect(find.text('Opening copies PNR 5013063932'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(copied, '5013063932',
        reason: 'the PNR must be on the clipboard before the link opens');
    expect(platformCalls.where((MethodCall c) => c.method == 'Clipboard.setData'),
        isNotEmpty);
    expect(
      find.textContaining('PNR 5013063932'),
      findsWidgets,
    );
  });

  testWidgets('any message with a link gets LINK DETECTED, Copy link and Open',
      (WidgetTester tester) async {
    late AppState state;
    String? copied;

    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));

    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('any_link');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/t.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: MessageDetailScreen(
            state: state,
            message: <String, Object?>{
              'id': 1,
              'sender': 'AD-EXAMPLE',
              'body': 'Track your parcel: https://example.com/track/ABC123. '
                  'Call us for help.',
              'received_at': DateTime.now().millisecondsSinceEpoch,
              'category': 'order',
              'starred': 0,
              'read': 1,
            },
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('LINKS IN THIS MESSAGE'), findsOneWidget);
    expect(find.text('LINK DETECTED'), findsOneWidget);
    expect(find.text('example.com'), findsOneWidget);
    expect(find.text('https://example.com/track/ABC123'), findsOneWidget);
    expect(find.text('Copy link'), findsOneWidget);
    expect(find.text('Open'), findsOneWidget);

    await tester.tap(find.byKey(const Key('message-link-copy')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(copied, 'https://example.com/track/ABC123');
    expect(find.text('Link copied'), findsOneWidget);
  });
}
