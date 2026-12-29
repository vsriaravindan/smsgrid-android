/// Scheduling reminders as real Android alarms.
///
/// The Dart side owns the data; Kotlin owns the clock. This bridge hands Kotlin
/// `(id, fire at, title, text)` and Kotlin re-arms it across reboots from its own
/// persisted copy, so a reminder scheduled on Tuesday still fires after the phone
/// restarts on Wednesday.
///
/// Everything is best-effort. A phone that refuses exact alarms, or a build
/// running where the channel does not exist (tests, desktop), must degrade to
/// "the reminder is still in the list" rather than throw.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One alarm to hand to the platform.
class ReminderAlarm {
  const ReminderAlarm({
    required this.id,
    required this.atMs,
    required this.title,
    required this.body,
  });

  final int id;
  final int atMs;
  final String title;
  final String body;

  Map<String, dynamic> toMap() => <String, dynamic>{
        'id': id,
        'at': atMs,
        'title': title,
        'body': body,
      };
}

class NotificationBridge {
  NotificationBridge({MethodChannel? channel})
      : _channel = channel ?? const MethodChannel('app.smsgrid/notifications');

  final MethodChannel _channel;

  /// Whether the platform side is there at all.
  bool _available = true;

  /// Replace every scheduled alarm with [alarms].
  ///
  /// Replace-all rather than diff: the list is small, and a diff that misses a
  /// cancellation leaves a phantom notification that the user cannot get rid of
  /// from inside the app.
  Future<void> sync(List<ReminderAlarm> alarms) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>(
        'sync',
        <String, dynamic>{'alarms': alarms.map((ReminderAlarm a) => a.toMap()).toList()},
      );
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('notification sync failed: ${error.message}');
    }
  }

  /// Post one arriving message notification, matching what native used to do
  /// directly from the receiver.
  Future<void> notifyMessage({
    required String sender,
    required String body,
    required int date,
    String code = '',
    int expiresAt = 0,
  }) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>('notifyMessage', <String, dynamic>{
        'sender': sender,
        'body': body,
        'date': date,
        // When the message carries a live code, native adds a "Copy code"
        // action straight to the notification.
        if (code.isNotEmpty) 'code': code,
        if (code.isNotEmpty && expiresAt > 0) 'expiresAt': expiresAt,
      });
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('message notify failed: ${error.message}');
    }
  }

  /// Post a notification immediately.
  ///
  /// Used for one-time codes: the whole value of an OTP is that it arrives without
  /// the user having to go looking for it.
  Future<void> showNow({
    required int id,
    required String title,
    required String body,
    String channel = 'smsgrid_otp',
    String code = '',
    int expiresAt = 0,
  }) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>('notify', <String, dynamic>{
        'id': id,
        'title': title,
        'body': body,
        'channel': channel,
        // `code` powers the notification's Copy code action; `expiresAt` lets
        // the card dismiss itself when the code is no longer valid.
        if (code.isNotEmpty) 'code': code,
        if (expiresAt > 0) 'expiresAt': expiresAt,
      });
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('notification failed: ${error.message}');
    }
  }

  /// Drop the sender's message conversation card (after it was read in the
  /// app, or its message hidden) and forget its bundled history.
  Future<void> cancelConversation(String sender) async {
    if (!_available || sender.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>(
        'cancelConversation',
        <String, dynamic>{'sender': sender},
      );
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('conversation cancel failed: ${error.message}');
    }
  }

  Future<void> cancelAll() async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>('cancelAll');
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('notification cancel failed: ${error.message}');
    }
  }

  /// Arm a one-off nudge to write a fresh backup in [atMs] milliseconds.
  Future<void> scheduleBackupReminder(int atMs) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>(
        'scheduleBackupReminder',
        <String, dynamic>{'at': atMs},
      );
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('backup reminder failed: ${error.message}');
    }
  }

  /// Publish the live one-time code to the home-screen widget.
  Future<void> updateOtpWidget({
    required String code,
    required String sender,
    String purpose = '',
    int expiresAt = 0,
  }) async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>('updateOtpWidget', <String, dynamic>{
        'code': code,
        'sender': sender,
        'purpose': purpose,
        'expiresAt': expiresAt,
      });
    } on MissingPluginException {
      _available = false;
    } on PlatformException catch (error) {
      debugPrint('widget update failed: ${error.message}');
    }
  }

  /// Whether the system will let an alarm ring on the exact minute.
  ///
  /// Three answers, not two: true, false, and null when the question could not be
  /// asked (an older build, a test with no platform). Settings prints a dash for
  /// null rather than "off", because a claim it could not check is not the same as
  /// a permission that was refused.
  Future<bool?> exactAlarmsAllowed() async {
    try {
      return await _channel.invokeMethod<bool>('exactAlarmsAllowed');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
