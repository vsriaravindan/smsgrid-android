/// Sending a message: the sent copy is stored at once, shown in the thread,
/// folded into the device sent-folder copy without duplicating, and reachable
/// from the bottom plus button and the thread's own message box.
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
import 'package:smsgrid/src/ui/compose_screen.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';
import 'package:smsgrid/src/ui/shell.dart';

const MethodChannel _kSmsChannel = MethodChannel('test.smsgrid/send_flow');
const MethodChannel _kPermissionChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');

class _Phone {
  final List<({String to, String body})> sent = <({String to, String body})>[];
  String? sendFailure;

  void install() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
      switch (call.method) {
        case 'sendSms':
          final String? failure = sendFailure;
          if (failure != null) {
            throw PlatformException(code: 'send_failed', message: failure);
          }
          final Map<Object?, Object?> args = call.arguments as Map<Object?, Object?>;
          sent.add((to: '${args['to']}', body: '${args['body']}'));
          return null;
        case 'searchContacts':
          return <Map<String, Object?>>[];
        case 'lookupContacts':
          return <String, String>{};
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(_kPermissionChannel, (MethodCall call) async {
      switch (call.method) {
        case 'checkPermissionStatus':
          return 1;
        case 'requestPermissions':
          final List<Object?> asked = call.arguments as List<Object?>;
          return <int, int>{
            for (final Object? value in asked) (value! as num).toInt(): 1,
          };
        default:
          return null;
      }
    });
    addTearDown(remove);
  }

  void remove() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, null);
    messenger.setMockMethodCallHandler(_kPermissionChannel, null);
  }
}

Future<AppState> _boot({
  required _Phone phone,
  String name = 'send',
}) async {
  final Directory dir = await Directory.systemTemp.createTemp(name);
  addTearDown(() => dir.delete(recursive: true));
  final Store store = await Store.open(path: '${dir.path}/t.db');
  addTearDown(store.close);
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final AppState state = AppState(
    store: store,
    engine: engine,
    bridge: SmsBridge(channel: _kSmsChannel),
  );
  addTearDown(state.dispose);
  state.phase = AppPhase.ready;
  await state.refreshCounts();
  return state;
}

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Widget _wrap(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: themeFor(Skin.darkSkin),
      home: SkinScope(skin: Skin.darkSkin, child: child),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('a sent copy is stored at once and the device sent copy folds into it', () async {
    final _Phone phone = _Phone()..install();
    final AppState state = await _boot(phone: phone, name: 'fold');
    final int at = DateTime.now().millisecondsSinceEpoch;
    await state.recordSentMessage(
      to: '9845012345',
      body: 'See you at six.',
      at: at,
    );
    final List<Map<String, Object?>> local =
        await state.store.messagesFromSender('9845012345');
    expect(local, hasLength(1));
    expect(local.single['direction'], 'out');
    expect(local.single['read'], 1);
    expect(local.single['body'], 'See you at six.');
    expect((local.single['external_id'] as String).startsWith('local_sent_'), isTrue);

    // Next inbox sync reads the same message back from content://sms/sent,
    // stamped by the provider 400 ms after ours.
    await state.store.ingest(
      externalId: 'sent_100',
      sender: '9845012345',
      body: 'See you at six.',
      receivedAt: at + 400,
      direction: 'out',
      read: true,
      engine: state.engine,
    );
    final List<Map<String, Object?>> after =
        await state.store.messagesFromSender('9845012345');
    expect(after, hasLength(1), reason: 'the sent-folder copy must not duplicate the local one');
    expect(after.single['external_id'], 'sent_100');

    // And ingesting the same sent-folder row again is a no-op.
    await state.store.ingest(
      externalId: 'sent_100',
      sender: '9845012345',
      body: 'See you at six.',
      receivedAt: at + 400,
      direction: 'out',
      read: true,
      engine: state.engine,
    );
    expect(await state.store.messagesFromSender('9845012345'), hasLength(1));
  });

  testWidgets('the message box inside a conversation sends and shows the bubble',
      (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    late AppState state;
    await tester.runAsync(() async {
      state = await _boot(phone: phone, name: 'thread_send');
      await state.store.ingest(
        externalId: 'in_1',
        sender: '9845012345',
        body: 'Are you free tonight?',
        receivedAt: DateTime.now().millisecondsSinceEpoch - 60000,
        engine: state.engine,
      );
    });

    await tester.pumpWidget(_wrap(
      SenderThreadScreen(state: state, address: '9845012345'),
    ));
    await _settle(tester);

    expect(find.text('Are you free tonight?'), findsOneWidget);
    expect(find.byKey(const Key('thread-send')), findsOneWidget);
    // Nothing typed: send is disabled.
    expect(
      tester.widget<IconButton>(find.byKey(const Key('thread-send'))).onPressed,
      isNull,
    );

    await tester.enterText(find.byType(TextField), 'Yes, at 6.');
    await tester.pump();
    await tester.tap(find.byKey(const Key('thread-send')));
    await _settle(tester);

    expect(phone.sent, hasLength(1));
    expect(phone.sent.single.to, '9845012345');
    expect(phone.sent.single.body, 'Yes, at 6.');
    expect(find.text('Yes, at 6.'), findsOneWidget,
        reason: 'the sent message must appear in the conversation at once');
    expect(find.text('You'), findsOneWidget);
    expect(find.text('2 messages'), findsOneWidget);

    final List<Map<String, Object?>> rows =
        (await tester.runAsync(() => state.store.messagesFromSender('9845012345')))!;
    expect(rows.last['direction'], 'out');
    expect(rows.last['body'], 'Yes, at 6.');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the compose screen records the sent message for the inbox and thread',
      (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    late AppState state;
    await tester.runAsync(() async {
      state = await _boot(phone: phone, name: 'compose_flow');
    });

    await tester.pumpWidget(_wrap(ComposeScreen(state: state)));
    await tester.enterText(find.byType(TextField).at(0), '9845012345');
    await tester.enterText(find.byType(TextField).at(1), 'Hello from compose');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await _settle(tester);

    final List<Map<String, Object?>> thread =
        (await tester.runAsync(() => state.store.messagesFromSender('9845012345')))!;
    expect(thread, hasLength(1));
    expect(thread.single['direction'], 'out');
    expect(thread.single['body'], 'Hello from compose');
    final List<Map<String, Object?>> inbox =
        (await tester.runAsync(() => state.store.messages()))!;
    expect(inbox.first['body'], 'Hello from compose');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });

  testWidgets('the bottom bar has a plus button that opens compose', (WidgetTester tester) async {
    final _Phone phone = _Phone()..install();
    late AppState state;
    await tester.runAsync(() async {
      state = await _boot(phone: phone, name: 'bottom_plus');
    });

    await tester.pumpWidget(_wrap(AppShell(state: state)));
    await _settle(tester);

    expect(find.byKey(const Key('bottom-compose')), findsOneWidget);
    await tester.tap(find.byKey(const Key('bottom-compose')));
    await _settle(tester);
    expect(find.byType(ComposeScreen), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
