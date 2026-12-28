/// Tapping a message notification must open **that** SMS, not the inbox.
///
/// Three paths reach the same screen and each is covered here:
///  * a live tap while the app is open: `MainActivity` calls `openNotification`
///    over the SMS channel, `SmsBridge` hands `{sender, date}` to `AppState`,
///    and the shell opens the matching message;
///  * a cold start: the launch intent is read once through `consumeOpenIntent`;
///  * a tap whose SMS cannot be found in the local database falls back to the
///    sender's conversation instead of leaving the owner at a bare inbox.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';
import 'package:smsgrid/src/ui/shell.dart';

import 'render_screens.dart' show loadFonts, wrap;

const MethodChannel _kSmsChannel = MethodChannel('app.smsgrid/sms');
const MethodChannel _kTestChannel = MethodChannel('test.smsgrid/notify_open');
const StandardMethodCodec _codec = StandardMethodCodec();
const Size kPhone = Size(390, 844);
const int kHour = 3600000;

const String kSender = '+919876501234';
const String kFirstBody = 'Dinner at eight tonight? Bring the blue umbrella.';
const String kSecondBody = 'Second message: I booked the table for four.';

Future<void> settle(WidgetTester tester, {int frames = 8}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _message(String channel, String method, Object? args) async {
  final ByteData data = _codec.encodeMethodCall(MethodCall(method, args));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channel, data, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  // -------------------------------------------------------------------------
  // The bridge itself: both the live tap and the cold-start hand-off.
  // -------------------------------------------------------------------------

  test('a live tap over the channel delivers sender and date', () async {
    final List<(String, int)> got = <(String, int)>[];
    SmsBridge(channel: _kTestChannel, onNotificationOpen: (String s, int d) => got.add((s, d)));
    final ByteData data = _codec.encodeMethodCall(
      const MethodCall('openNotification', <String, Object?>{'sender': kSender, 'date': 1234}),
    );
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(_kTestChannel.name, data, (_) {});
    expect(got, <(String, int)>[(kSender, 1234)]);
  });

  test('consumeOpenIntent reads a cold-start tap and tolerates none', () async {
    Map<String, Object?>? answer = <String, Object?>{
      'sender': kSender,
      'date': 9876,
    };
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kTestChannel, (MethodCall call) async {
      if (call.method == 'consumeOpenIntent') return answer;
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kTestChannel, null));

    final SmsBridge bridge = SmsBridge(channel: _kTestChannel);
    final ({String sender, int date})? open = await bridge.consumeOpenIntent();
    expect(open, (sender: kSender, date: 9876));

    answer = null;
    expect(await bridge.consumeOpenIntent(), isNull);
  });

  // -------------------------------------------------------------------------
  // Widget flows through the real AppShell and AppState.
  // -------------------------------------------------------------------------

  int dbCounter = 0;

  Future<(AppState, Store, int firstAt, int secondAt)> boot(WidgetTester tester) async {
    late AppState state;
    late Store store;
    late int firstAt;
    late int secondAt;
    await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_notify_${dbCounter++}');
      addTearDown(() => dir.delete(recursive: true));
      store = await Store.open(path: '${dir.path}/t.db');
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;
      firstAt = now - 3 * kHour;
      secondAt = now - 1 * kHour;
      await store.ingest(
        externalId: 'n1', sender: kSender, body: kFirstBody, receivedAt: firstAt, engine: engine,
      );
      await store.ingest(
        externalId: 'n2', sender: kSender, body: kSecondBody, receivedAt: secondAt, engine: engine,
      );
      await store.ingest(
        externalId: 'n3', sender: 'AD-OTHER', body: 'Other sender message — parcel shipped.',
        receivedAt: secondAt, engine: engine,
      );
      // No bridge passed: the default SmsBridge is the production one on
      // app.smsgrid/sms, wired to AppState's own notification callback.
      state = AppState(store: store, engine: engine);
      state.phase = AppPhase.ready;
      state.localCount = await store.messageCount();
      state.unreadCount = await store.unreadCount();
      state.deviceCount = state.localCount;
      state.synced = true;
    });
    addTearDown(() async {
      await tester.runAsync(() async {
        state.dispose();
        await store.close();
      });
    });
    return (state, store, firstAt, secondAt);
  }

  Map<String, Object?>? coldOpen;
  void mockChannel() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
      if (call.method == 'consumeOpenIntent') return coldOpen;
      if (call.method == 'searchContacts') return <Map<String, Object?>>[];
      if (call.method == 'lookupContacts') return <String, String>{};
      return null;
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kSmsChannel, null));
  }

  Future<void> pumpShell(WidgetTester tester, AppState state) async {
    tester.view.physicalSize = kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(AppShell(state: state), Skin.darkSkin));
    await settle(tester);
  }

  testWidgets('a cold start from a notification opens that exact SMS',
      (WidgetTester tester) async {
    mockChannel();
    final (AppState state, Store store, int firstAt, int secondAt) = await boot(tester);
    coldOpen = <String, Object?>{'sender': kSender, 'date': firstAt};
    await tester.runAsync(() => state.checkNotificationOpen());

    await pumpShell(tester, state);

    expect(find.byType(MessageDetailScreen), findsOneWidget,
        reason: 'the tapped notification must open the message, not leave the inbox');
    expect(find.textContaining('Dinner at eight tonight'), findsOneWidget);
    expect(find.textContaining('table for four'), findsNothing,
        reason: 'the newer message from the same sender was opened instead');

    final int firstId = (await tester.runAsync(() async {
      final List<Map<String, Object?>> rows = await store.messagesFromSender(kSender);
      return (rows.first['id'] as num).toInt();
    }))!;
    final Map<String, Object?>? row =
        await tester.runAsync<Map<String, Object?>?>(() => store.liveMessage(firstId));
    expect(row?['read'], 1, reason: 'opening the message marks it read');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
    expect(secondAt, greaterThan(firstAt));
  });

  testWidgets('a tap while the app is open pushes that message onto the open shell',
      (WidgetTester tester) async {
    mockChannel();
    final (AppState state, _, _, int secondAt) = await boot(tester);
    coldOpen = null;
    await tester.runAsync(() => state.checkNotificationOpen());
    await pumpShell(tester, state);
    expect(find.byType(MessageDetailScreen), findsNothing);

    await _message(_kSmsChannel.name, 'openNotification', <String, Object?>{
      'sender': kSender,
      'date': secondAt,
    });
    await settle(tester);

    expect(find.byType(MessageDetailScreen), findsOneWidget);
    expect(find.textContaining('table for four'), findsOneWidget);
    expect(find.textContaining('Dinner at eight tonight'), findsNothing,
        reason: 'the exact message named by the notification must win over the older one');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('an unknown or not-yet-imported SMS opens its sender conversation instead',
      (WidgetTester tester) async {
    mockChannel();
    final (AppState state, _, _, _) = await boot(tester);
    coldOpen = <String, Object?>{'sender': kSender, 'date': 0};
    await tester.runAsync(() => state.checkNotificationOpen());

    await pumpShell(tester, state);

    expect(find.byType(SenderThreadScreen), findsOneWidget);
    expect(find.byType(MessageDetailScreen), findsNothing);
    expect(find.textContaining('Dinner at eight tonight'), findsOneWidget);
    expect(find.textContaining('table for four'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
