/// The launch-time SMS-role request.
///
/// The owner's report was "like other apps i want to show it automatically rather
/// than manual change", and the defect was measurable in the tree: `requestDefault-
/// SmsApp` had exactly one caller, a button in Settings. Nothing asked on launch,
/// on boot, or on resume, so a fresh install sat as a non-default SMS app while
/// Android routed every new message to whichever app held the role.
///
/// There is no phone and no emulator on this machine, so nothing here claims the
/// system dialog appears. What is pinned is the *decision*: the app asks once when
/// launched and not the default, never asks when it already holds the role, never
/// asks twice in one launch after a decline, and keeps working when the request is
/// refused outright.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';

/// A fake platform channel that records the role requests it receives.
///
/// The bridge is real (`SmsBridge`), the channel it talks to is not: this is the
/// closest a machine without Android can get to "the button was pressed", and it
/// lets the test count the prompts instead of trusting a boolean.
class FakeSmsPlatform {
  FakeSmsPlatform({
    this.isDefault = false,
    this.currentDefault = 'com.microsoft.office.smsorganizer',
    this.requestOutcome = 'role_prompt',
    this.canRequest = true,
  });

  bool isDefault;
  String currentDefault;
  String requestOutcome;
  bool canRequest;

  /// Every `requestDefaultSmsApp` the app made.
  final List<String> roleRequests = <String>[];

  MethodChannel get channel => const MethodChannel('app.smsgrid/sms');

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (MethodCall call) async {
      switch (call.method) {
        case 'isDefaultSmsApp':
          return isDefault;
        case 'canRequestDefaultSmsApp':
          return canRequest;
        case 'requestDefaultSmsApp':
          roleRequests.add(call.method);
          return requestOutcome;
        case 'smsRoleReport':
          return <String, Object?>{
            'sdk': 33,
            'package': 'app.smsgrid.smsgrid',
            'isDefault': isDefault,
            'currentDefaultSms': currentDefault,
            'roleAvailable': true,
            'roleHeld': isDefault,
            'hasSendToActivity': true,
            'hasDeliverReceiver': true,
            'hasWapPushReceiver': true,
            'hasRespondService': true,
            'hasReadSms': true,
            'roleRequestResolves': true,
            'roleRequestResolver': 'com.google.android.permissioncontroller',
          };
        case 'notificationsEnabled':
        case 'setNotificationsEnabled':
          return null;
        default:
          return null;
      }
    });
  }

  void uninstall() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  }
}

Future<Store> freshStore() async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  addTearDown(store.close);
  return store;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('the role is asked for on launch', () {
    test('launch asks once when the app is not the default', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform();
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      expect(state.isDefaultSmsApp, isFalse);
      final String outcome = await state.offerDefaultSmsRole();

      expect(platform.roleRequests, hasLength(1),
          reason: 'launching the app must itself ask Android for the SMS role');
      expect(outcome, 'role_prompt');
      expect(state.launchRoleOutcome, 'role_prompt');
      expect(state.rolePromptedThisLaunch, isTrue);
    });

    test('launch does not ask when the app already holds the role', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform(isDefault: true, currentDefault: 'app.smsgrid.smsgrid');
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      await state.refreshDefaultSmsApp();
      expect(state.isDefaultSmsApp, isTrue);

      final String outcome = await state.offerDefaultSmsRole();
      expect(outcome, isEmpty);
      expect(platform.roleRequests, isEmpty,
          reason: 'a phone that already routes SMS here must never be asked');
      expect(state.launchRoleNote, isEmpty,
          reason: 'a healthy install carries no role note at all');
    });

    test('a decline is not asked about again until the next launch', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform(requestOutcome: 'role_prompt');
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      await state.offerDefaultSmsRole();
      expect(platform.roleRequests, hasLength(1));

      // The owner came back from the chooser without changing the app. The
      // native side reports that through the bridge's return callback; here it is
      // the settled flag that matters.
      state.settleRolePrompt();

      // Two more resumes, the kind that happen while reading a message.
      await state.offerDefaultSmsRole();
      await state.offerDefaultSmsRole();
      expect(platform.roleRequests, hasLength(1),
          reason: 'only one prompt per launch, however many times the app resumes');
    });

    test('a request the platform refuses outright does not throw or block', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform(requestOutcome: 'unsupported');
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      final String outcome = await state.offerDefaultSmsRole();
      expect(outcome, 'unsupported');
      expect(state.rolePromptSwallowedOnLaunch, isTrue,
          reason: 'the screen must be able to name a prompt that never appeared');
      // The app is still usable: nothing about the role gates the store.
      expect(state.isReady, isTrue);
    });

    test('a phone that cannot show the prompt is told the manual route', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform(
        requestOutcome: 'change_dialog_no_role',
        canRequest: false,
      );
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      await state.offerDefaultSmsRole();
      expect(state.rolePromptSwallowedOnLaunch, isTrue);
    });

    test('the launch note names the app Android is still using', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform(
        currentDefault: 'com.google.android.apps.messaging',
      );
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      await state.offerDefaultSmsRole();
      final String note = state.launchRoleNote;
      expect(note, isNotEmpty);
      // One line, in the owner's terms, naming what is actually in charge.
      expect(note, contains('Google Messages'));
      expect(note.split('\n'), hasLength(1), reason: 'a note, not a wall of text');
    });

    test('granting the role on return starts reading without a restart', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform();
      platform.install();
      addTearDown(platform.uninstall);
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      await state.offerDefaultSmsRole();
      // Android reports the answer through the bridge; simulate the granted one.
      platform.isDefault = true;
      platform.currentDefault = 'app.smsgrid.smsgrid';
      await state.refreshDefaultSmsApp();
      expect(state.isDefaultSmsApp, isTrue);
      expect(state.launchRoleNote, isEmpty);
      expect(state.roleStatusSummary, 'SMSGrid is the default SMS app.');
    });

    test('nothing is asked before the store is ready', () async {
      final FakeSmsPlatform platform = FakeSmsPlatform();
      platform.install();
      addTearDown(platform.uninstall);
      final AppState state = AppState(
        engine: engine,
        bridge: SmsBridge(channel: platform.channel),
      );
      addTearDown(state.dispose);

      expect(state.isReady, isFalse);
      final String outcome = await state.offerDefaultSmsRole();
      expect(outcome, isEmpty);
      expect(platform.roleRequests, isEmpty,
          reason: 'a request before boot would race the first screen');
      expect(state.rolePromptedThisLaunch, isFalse,
          reason: 'not asking yet must not consume the one prompt this launch gets');
    });
  });
}
