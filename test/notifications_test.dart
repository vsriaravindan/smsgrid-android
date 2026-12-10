/// The notification bridge against a faked platform channel.
///
/// Why this exists: a reschedule on every app resume used to cancel *every*
/// notification the app had posted, so an arriving-message alert the owner had
/// not read yet vanished when they opened the app. The bug lived in Kotlin, and
/// there is no device here to observe it on — so the contract is pinned on the
/// Dart side of the channel seam instead: `sync` may only ever invoke `'sync'`,
/// which in Kotlin cancels the alarms it armed and touches nothing in the shade.
/// `cancelAll()` is the notifications switch and is the only caller of
/// `'cancelAll'`, which does clear the shade.
///
/// If somebody reintroduces a `cancelAll()` call inside `sync`, the first group
/// below fails.
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/data/notifications.dart';

const MethodChannel _kChannel = MethodChannel('app.smsgrid/notifications');

/// Records every method the bridge asks the platform to run.
class _Recorder {
  final List<String> methods = <String>[];
  final List<Object?> arguments = <Object?>[];

  void install() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kChannel, (MethodCall call) async {
      methods.add(call.method);
      arguments.add(call.arguments);
      return null;
    });
    addTearDown(remove);
  }

  void remove() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_kChannel, null);
  }
}

/// A failing platform, to prove the bridge swallows it instead of crashing a sync.
class _FailingPlatform {
  void install() {
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kChannel, (MethodCall call) async {
      throw PlatformException(code: 'boom', message: 'alarm manager refused');
    });
    addTearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_kChannel, null);
    });
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const List<ReminderAlarm> alarms = <ReminderAlarm>[
    ReminderAlarm(id: 11, atMs: 1765000000000, title: 'HDFC bill', body: 'Rs 4,320 due'),
    ReminderAlarm(id: 12, atMs: 1765100000000, title: 'Parcel', body: 'Out for delivery'),
  ];

  group('sync', () {
    test('invokes sync and never cancelAll', () async {
      final _Recorder recorder = _Recorder()..install();
      await NotificationBridge(channel: _kChannel).sync(alarms);

      expect(recorder.methods, <String>['sync'],
          reason: 'a reschedule must not clear the notification shade');
      expect(recorder.methods, isNot(contains('cancelAll')));
    });

    test('passes the alarms through as id/at/title/body maps', () async {
      final _Recorder recorder = _Recorder()..install();
      await NotificationBridge(channel: _kChannel).sync(alarms);

      final Map<Object?, Object?> payload =
          recorder.arguments.single! as Map<Object?, Object?>;
      final List<Object?> raw = payload['alarms']! as List<Object?>;
      expect(raw, hasLength(2));
      expect(raw.first, <String, dynamic>{
        'id': 11,
        'at': 1765000000000,
        'title': 'HDFC bill',
        'body': 'Rs 4,320 due',
      });
    });

    test('an empty list still goes through sync, not cancelAll', () async {
      final _Recorder recorder = _Recorder()..install();
      await NotificationBridge(channel: _kChannel).sync(<ReminderAlarm>[]);

      expect(recorder.methods, <String>['sync']);
      expect(recorder.methods, isNot(contains('cancelAll')));
    });

    test('a refusing platform does not throw at the caller', () async {
      _FailingPlatform().install();
      await expectLater(
        NotificationBridge(channel: _kChannel).sync(alarms),
        completes,
      );
    });
  });

  group('cancelAll', () {
    test('is the only path that invokes cancelAll', () async {
      final _Recorder recorder = _Recorder()..install();
      await NotificationBridge(channel: _kChannel).cancelAll();

      expect(recorder.methods, <String>['cancelAll']);
      expect(recorder.methods, isNot(contains('sync')));
    });
  });

  group('showNow', () {
    test('invokes notify with the default OTP channel', () async {
      final _Recorder recorder = _Recorder()..install();
      await NotificationBridge(channel: _kChannel)
          .showNow(id: 7, title: 'Code', body: '481920');

      expect(recorder.methods, <String>['notify']);
      final Map<Object?, Object?> payload =
          recorder.arguments.single! as Map<Object?, Object?>;
      expect(payload['id'], 7);
      expect(payload['channel'], 'smsgrid_otp');
    });

    // `showNow` had no caller at all until the data layer could answer "which code
    // is about to expire?". The query is tested against real SQLite in
    // store_test.dart; what these two pin is that the bridge is safe to call on a
    // sweep — it must not throw, and it must not fall back to `cancelAll` (which
    // would wipe the shade every time a code arrived).
    test('a code notification is one notify, never a cancelAll', () async {
      final _Recorder recorder = _Recorder()..install();
      final NotificationBridge bridge = NotificationBridge(channel: _kChannel);
      await bridge.showNow(id: 21, title: 'HDFC Bank', body: 'Your code is 482913');

      expect(recorder.methods, <String>['notify']);
      expect(recorder.methods, isNot(contains('cancelAll')));
      expect(recorder.methods, isNot(contains('sync')),
          reason: 'posting a code must not reschedule the reminder alarms');
    });

    test('a refusing platform does not throw at the caller', () async {
      _FailingPlatform().install();
      await expectLater(
        NotificationBridge(channel: _kChannel)
            .showNow(id: 22, title: 'Code', body: '111111'),
        completes,
      );
    });
  });
}
