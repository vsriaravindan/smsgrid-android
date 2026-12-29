/// Settings → Messages: when SMSGrid is the default SMS app but another SMS app
/// still holds RECEIVE_SMS, the card names it and offers a one-tap jump to that
/// app's notification settings (Android keeps sending it SMS_RECEIVED).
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
import 'package:smsgrid/src/ui/settings_screen.dart';

import 'render_screens.dart' as render;

Future<void> _settle(WidgetTester tester, {int frames = 10}) async {
  for (int i = 0; i < frames; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 80));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('names the other SMS app and opens its notification settings',
      (WidgetTester tester) async {
    const MethodChannel channel = MethodChannel('test.smsgrid/settings_bridge');
    final List<String> opened = <String>[];
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      if (call.method == 'openAppNotificationSettings') {
        opened.add('${(call.arguments as Map<Object?, Object?>)['package']}');
        return true;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final AppState state = (await tester.runAsync(() async {
      final Directory dir = await Directory.systemTemp.createTemp('smsgrid_other_sms_');
      addTearDown(() => dir.delete(recursive: true));
      final Store store = await Store.open(path: '${dir.path}/o.db');
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final AppState s = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: channel),
      );
      s.phase = AppPhase.ready;
      s.isDefaultSmsApp = true;
      s.otherSmsApps = <Map<String, String>>[
        <String, String>{
          'package': 'com.microsoft.android.smsorganizer',
          'label': 'SMS Organizer',
        },
      ];
      return s;
    }))!;
    addTearDown(state.dispose);

    await tester.pumpWidget(render.wrap(SettingsScreen(state: state), Skin.darkSkin));
    await _settle(tester);

    final Finder card = find.text('Another SMS app can still alert');
    await tester.scrollUntilVisible(card, 250,
        scrollable: find.byType(Scrollable).first);
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.textContaining('SMS Organizer'), findsWidgets);

    final Finder button = find.text('Turn off SMS Organizer alerts');
    await tester.ensureVisible(button);
    await tester.tap(button);
    await _settle(tester, frames: 4);

    expect(opened, <String>['com.microsoft.android.smsorganizer']);
  });
}
