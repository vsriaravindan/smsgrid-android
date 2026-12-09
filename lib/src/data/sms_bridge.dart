/// Bridge to the native Android SMS inbox.
///
/// The native side (`MainActivity.kt`) queries `content://sms/inbox` and drains
/// the buffer that `SmsReceiver.kt` fills when a message arrives while the app is
/// running. Everything else — classification, extraction, storage — happens in
/// Dart, so behaviour is testable without a device and identical to the
/// reference implementation.
library;

import 'package:flutter/services.dart';

/// One SMS as read from the device.
class DeviceSms {
  const DeviceSms({
    required this.id,
    required this.address,
    required this.body,
    required this.date,
    this.read = false,
  });

  final String id;
  final String address;
  final String body;
  final int date;
  final bool read;

  factory DeviceSms.fromMap(Map<dynamic, dynamic> map) {
    return DeviceSms(
      id: '${map['id']}',
      address: '${map['address'] ?? ''}',
      body: '${map['body'] ?? ''}',
      date: (map['date'] as num?)?.toInt() ?? 0,
      read: map['read'] == true,
    );
  }
}

/// Thrown when the user has not granted SMS permission.
class SmsPermissionException implements Exception {
  const SmsPermissionException(this.message);
  final String message;
  @override
  String toString() => 'SmsPermissionException: $message';
}

/// Thrown when the platform refused to send a message.
class SmsSendException implements Exception {
  const SmsSendException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SmsBridge {
  SmsBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('app.smsgrid/sms');

  final MethodChannel _channel;

  /// Read inbox messages, newest first.
  ///
  /// [since] limits to messages received after that epoch-ms instant, which is
  /// how a repeat sync avoids re-reading the whole inbox.
  Future<List<DeviceSms>> readInbox({int limit = 2000, int? since}) async {
    try {
      final List<dynamic>? rows = await _channel.invokeMethod<List<dynamic>>(
        'readInbox',
        <String, dynamic>{'limit': limit, 'since': ?since},
      );
      if (rows == null) return const <DeviceSms>[];
      return _decode(rows);
    } on PlatformException catch (error) {
      if (error.code == 'no_permission') {
        throw SmsPermissionException(error.message ?? 'SMS permission was not granted');
      }
      rethrow;
    }
  }

  /// Take the messages `SmsReceiver` buffered since the last call.
  ///
  /// This is the live path: a message that arrives while the app is open lands
  /// here within the same second, instead of waiting for the next inbox sweep.
  /// Returns an empty list on any platform that does not implement the channel,
  /// because "no buffered messages" is the correct answer there.
  Future<List<DeviceSms>> drainPending() async {
    try {
      final List<dynamic>? rows = await _channel.invokeMethod<List<dynamic>>('drainPending');
      if (rows == null) return const <DeviceSms>[];
      return _decode(rows);
    } on MissingPluginException {
      return const <DeviceSms>[];
    } on PlatformException {
      return const <DeviceSms>[];
    }
  }

  /// Mirror the notification switch natively.
  ///
  /// The receiver posts notifications with the app closed, so it cannot read the
  /// Dart-side setting; it has to be copied to native storage when it changes.
  Future<void> setNotificationsEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<void>(
        'setNotificationsEnabled',
        <String, dynamic>{'enabled': enabled},
      );
    } on MissingPluginException {
      // Tests and non-Android builds have no native side.
    } on PlatformException {
      // A failed mirror only affects background alerts.
    }
  }

  /// Whether the OS currently treats SMSGrid as the SMS app.
  Future<bool> isDefaultSmsApp() async {
    try {
      return await _channel.invokeMethod<bool>('isDefaultSmsApp') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Open Android's own Default apps screen, which no OEM skin can swallow.
  Future<bool> openDefaultAppsSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openDefaultAppsSettings') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Whether this Android version can show a role prompt at all.
  Future<bool> canRequestDefaultSmsApp() async {
    try {
      return await _channel.invokeMethod<bool>('canRequestDefaultSmsApp') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Ask the OS for the SMS role. Returns what the platform did, so the UI can say
  /// "the prompt is open" rather than nothing at all.
  Future<String> requestDefaultSmsApp() async {
    try {
      return await _channel.invokeMethod<String>('requestDefaultSmsApp') ?? 'unknown';
    } on MissingPluginException {
      return 'unsupported';
    } on PlatformException catch (error) {
      return 'error:${error.message}';
    }
  }

  /// What this device thinks of our default-SMS eligibility.
  Future<Map<String, Object?>> smsRoleReport() async {
    try {
      final Map<Object?, Object?>? raw =
          await _channel.invokeMethod<Map<Object?, Object?>>('smsRoleReport');
      if (raw == null) return <String, Object?>{};
      return raw.map((Object? k, Object? v) => MapEntry('$k', v));
    } on MissingPluginException {
      return <String, Object?>{};
    } on PlatformException {
      return <String, Object?>{};
    }
  }

  /// A compose request handed over by a `sms:` / `smsto:` intent, once.
  ///
  /// Android sends these when the user taps a phone number, or when another app
  /// asks to compose a message. Because SMSGrid can now be the default SMS app it
  /// has to answer them.
  Future<({String to, String body})?> consumeComposeIntent() async {
    try {
      final Map<dynamic, dynamic>? data =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('consumeComposeIntent');
      if (data == null) return null;
      return (to: '${data['to'] ?? ''}', body: '${data['body'] ?? ''}');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Send one SMS. Only ever called from a screen the user is looking at.
  Future<void> sendSms({required String to, required String body}) async {
    try {
      await _channel.invokeMethod<void>('sendSms', <String, dynamic>{'to': to, 'body': body});
    } on PlatformException catch (error) {
      throw SmsSendException(error.message ?? 'Could not send the message');
    }
  }

  /// How many inbox messages the device reports, without reading their bodies.
  Future<int> countInbox() async {
    try {
      final int? count = await _channel.invokeMethod<int>('countInbox');
      return count ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException catch (error) {
      if (error.code == 'no_permission') {
        throw SmsPermissionException(error.message ?? 'SMS permission was not granted');
      }
      rethrow;
    }
  }

  List<DeviceSms> _decode(List<dynamic> rows) => rows
      .whereType<Map<dynamic, dynamic>>()
      .map(DeviceSms.fromMap)
      .where((DeviceSms s) => s.body.isNotEmpty)
      .toList(growable: false);
}
