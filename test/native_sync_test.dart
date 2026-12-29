/// Native receivers (notification "Mark as read", reminder Done/Snooze) write
/// SQLite directly while the app runs. They announce it with a `dataChanged`
/// call over the SMS channel; these tests pin the bridge hop, the state bump and
/// the "cancel conversation" call that drops a card once the app read its SMS.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/notifications.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';

const MethodChannel _kSmsChannel = MethodChannel('app.smsgrid/sms');
const MethodChannel _kNotifyChannel = MethodChannel('test.smsgrid/notify_bridge');
const StandardMethodCodec _codec = StandardMethodCodec();

Future<void> _nativeCall(String channel, String method, [Object? args]) async {
  final ByteData data = _codec.encodeMethodCall(MethodCall(method, args));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channel, data, (_) {});
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('SmsBridge routes a native dataChanged call to onDataChanged', () async {
    int calls = 0;
    SmsBridge(channel: _kSmsChannel, onDataChanged: () => calls++);
    await _nativeCall(_kSmsChannel.name, 'dataChanged');
    expect(calls, 1);
  });

  test('a native dataChanged bumps dataVersion and notifies the UI', () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_native_sync_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/n.db');
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);
    state.phase = AppPhase.ready;
    final int before = state.dataVersion;
    int notified = 0;
    state.addListener(() => notified++);

    await _nativeCall(_kSmsChannel.name, 'dataChanged');
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(state.dataVersion, greaterThan(before),
        reason: 'kept-alive tabs reload on a dataVersion change');
    expect(notified, greaterThan(0), reason: 'the shell is told to rebuild');
  });

  test('dismissConversationNotification tells native to drop that sender card', () async {
    final List<String> calls = <String>[];
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kNotifyChannel, (MethodCall call) async {
      if (call.method == 'cancelConversation') {
        calls.add('${(call.arguments as Map<Object?, Object?>)['sender']}');
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_kNotifyChannel, null));

    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_native_sync2_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/n2.db');
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    final AppState state = AppState(
      store: store,
      engine: engine,
      notifications: NotificationBridge(channel: _kNotifyChannel),
    );
    addTearDown(state.dispose);
    state.phase = AppPhase.ready;

    await state.dismissConversationNotification('VM-HDFCBK');
    expect(calls, <String>['VM-HDFCBK']);
  });

  test('otherSmsApps maps the native list and openAppNotificationSettings reports success',
      () async {
    const MethodChannel channel = MethodChannel('test.smsgrid/other_apps');
    final List<String> opened = <String>[];
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method == 'otherSmsApps') {
        return <Map<String, Object?>>[
          <String, Object?>{
            'package': 'com.microsoft.android.smsorganizer',
            'label': 'SMS Organizer',
          },
        ];
      }
      if (call.method == 'openAppNotificationSettings') {
        opened.add('${(call.arguments as Map<Object?, Object?>)['package']}');
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final SmsBridge bridge = SmsBridge(channel: channel);
    final List<Map<String, String>> apps = await bridge.otherSmsApps();
    expect(apps, hasLength(1));
    expect(apps.single['package'], 'com.microsoft.android.smsorganizer');
    expect(apps.single['label'], 'SMS Organizer');
    expect(await bridge.openAppNotificationSettings('com.microsoft.android.smsorganizer'), isTrue);
    expect(opened, <String>['com.microsoft.android.smsorganizer']);
  });
}
