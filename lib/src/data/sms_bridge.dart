/// Bridge to the native Android SMS inbox and sent folder.
///
/// The native side (`MainActivity.kt`) queries `content://sms/inbox` and
/// `content://sms/sent`, and drains the buffer that `SmsReceiver.kt` fills when a
/// message arrives while the app is running. Everything else — classification,
/// extraction, storage — happens in Dart, so behaviour is testable without a
/// device and identical to the reference implementation.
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
    this.sim,
  });

  final String id;
  final String address;
  final String body;
  final int date;
  final bool read;

  /// "SIM 1" / "SIM 2" when the provider reported a subscription id.
  final String? sim;

  factory DeviceSms.fromMap(Map<dynamic, dynamic> map) {
    return DeviceSms(
      id: '${map['id']}',
      address: '${map['address'] ?? ''}',
      body: '${map['body'] ?? ''}',
      date: (map['date'] as num?)?.toInt() ?? 0,
      read: map['read'] == true,
      sim: map['sim'] as String?,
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
  SmsBridge({
    MethodChannel? channel,
    this.onRoleReturned,
    this.onNotificationOpen,
    this.onDataChanged,
  }) : _channel = channel ?? const MethodChannel('app.smsgrid/sms') {
    _registerRoleCallback();
  }

  /// Listen for the native side saying the owner came back from the chooser, or
  /// tapped a message notification while the app was already running.
  ///
  /// Registered only when somebody is listening, and only when a binding exists:
  /// a plain `test()` body constructs this class without `WidgetsFlutterBinding`,
  /// where `setMethodCallHandler` asserts. Registering unconditionally turned
  /// every data test that happens to build a bridge into a failure.
  void _registerRoleCallback() {
    if (onRoleReturned == null && onNotificationOpen == null && onDataChanged == null) {
      return;
    }
    try {
      _channel.setMethodCallHandler(_handleNativeCall);
    } catch (_) {
      // No binding: no role request can arrive, and nothing to report it to.
    }
  }

  /// Called when the owner returns from the system role screen.
  final void Function(Map<String, Object?> result)? onRoleReturned;

  /// Called when a message notification was tapped while the app was open:
  /// `{sender, date}` identifies the SMS to open.
  final void Function(String sender, int date)? onNotificationOpen;

  /// Called when a native receiver (notification "Mark as read", reminder Done
  /// or Snooze) changed SQLite while the app was running.
  final void Function()? onDataChanged;

  final MethodChannel _channel;

  Future<Object?> _handleNativeCall(MethodCall call) async {
    if (call.method == 'roleRequestReturned') {
      final Map<Object?, Object?> raw =
          (call.arguments as Map<Object?, Object?>?) ?? <Object?, Object?>{};
      onRoleReturned?.call(
        raw.map((Object? k, Object? v) => MapEntry('$k', v)),
      );
    } else if (call.method == 'openNotification') {
      final Map<Object?, Object?> raw =
          (call.arguments as Map<Object?, Object?>?) ?? <Object?, Object?>{};
      onNotificationOpen?.call(
        '${raw['sender'] ?? ''}',
        (raw['date'] as num?)?.toInt() ?? 0,
      );
    } else if (call.method == 'dataChanged') {
      onDataChanged?.call();
    }
    return null;
  }

  /// A notification tap from a cold start: the sender and timestamp of the SMS
  /// the notification announced, handed over once.
  Future<({String sender, int date})?> consumeOpenIntent() async {
    try {
      final Map<dynamic, dynamic>? data =
          await _channel.invokeMethod<Map<dynamic, dynamic>>('consumeOpenIntent');
      if (data == null) return null;
      return (
        sender: '${data['sender'] ?? ''}',
        date: (data['date'] as num?)?.toInt() ?? 0,
      );
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Display names for sender addresses, keyed by the address as stored.
  ///
  /// Empty when READ_CONTACTS is denied: the app then keeps showing the number,
  /// which is the honest fallback rather than a blank row.
  Future<Map<String, String>> lookupContacts(List<String> numbers) async {
    if (numbers.isEmpty) return <String, String>{};
    try {
      final Map<Object?, Object?>? raw = await _channel.invokeMethod<Map<Object?, Object?>>(
        'lookupContacts',
        <String, dynamic>{'numbers': numbers},
      );
      if (raw == null) return <String, String>{};
      return raw.map((Object? k, Object? v) => MapEntry('$k', '$v'));
    } on MissingPluginException {
      return <String, String>{};
    } on PlatformException {
      return <String, String>{};
    }
  }

  /// Contacts matching [query], for the compose screen's picker.
  /// Fetch matching contacts. A [limit] of 0 (the default) returns every
  /// contact — the phonebook picker must not silently stop at the first 30.
  Future<List<({String name, String number})>> searchContacts(String query,
      {int limit = 0}) async {
    try {
      final List<Object?>? raw = await _channel.invokeMethod<List<Object?>>(
        'searchContacts',
        <String, dynamic>{'query': query, 'limit': limit},
      );
      if (raw == null) return const <({String name, String number})>[];
      return <({String name, String number})>[
        for (final Object? item in raw)
          if (item is Map)
            (
              name: '${item['name'] ?? ''}',
              number: '${item['number'] ?? ''}',
            ),
      ];
    } on MissingPluginException {
      return const <({String name, String number})>[];
    } on PlatformException {
      return const <({String name, String number})>[];
    }
  }

  /// Read inbox messages, newest first.
  ///
  /// [since] limits to messages received after that epoch-ms instant, which is
  /// how a repeat sync avoids re-reading the whole inbox.
  ///
  /// [beforeDate] + [beforeId] are a keyset cursor for the next older page:
  /// "(date, _id) strictly before" the last row of the previous page. A mailbox
  /// larger than one page is swept in pages instead of silently capping at
  /// [limit] and never finishing its full sweep.
  Future<List<DeviceSms>> readInbox({
    int limit = 2000,
    int? since,
    int? beforeDate,
    String? beforeId,
  }) async {
    try {
      final List<dynamic>? rows = await _channel.invokeMethod<List<dynamic>>(
        'readInbox',
        <String, dynamic>{
          'limit': limit,
          'since': ?since,
          'beforeDate': ?beforeDate,
          'beforeId': ?beforeId,
        },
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

  /// Read sent messages, newest first.
  ///
  /// The mirror of [readInbox] over `content://sms/sent`. It is a separate
  /// channel method rather than a flag on `readInbox` so a Dart build newer than
  /// the native side degrades to "no outbound messages" (an absent method) rather
  /// than to a crash on an unknown argument.
  ///
  /// `MissingPluginException` returns empty for the same reason [drainPending]
  /// does: on a platform without this channel, "nothing sent" is the truth, and a
  /// conversation that cannot be shown as two-sided must still render.
  Future<List<DeviceSms>> readOutbox({
    int limit = 500,
    int? since,
    int? beforeDate,
    String? beforeId,
  }) async {
    try {
      final List<dynamic>? rows = await _channel.invokeMethod<List<dynamic>>(
        'readOutbox',
        <String, dynamic>{
          'limit': limit,
          'since': ?since,
          'beforeDate': ?beforeDate,
          'beforeId': ?beforeId,
        },
      );
      if (rows == null) return const <DeviceSms>[];
      return _decode(rows);
    } on MissingPluginException {
      return const <DeviceSms>[];
    } on PlatformException catch (error) {
      if (error.code == 'no_permission') {
        throw SmsPermissionException(error.message ?? 'SMS permission was not granted');
      }
      // A provider that refuses the sent folder must not cost the inbox read that
      // already succeeded, so a failure here is "no outbound" and not a dead sync.
      return const <DeviceSms>[];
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

  /// Other SMS apps installed with the SMS permission. Android still delivers
  /// SMS_RECEIVED to them when SMSGrid is the default app, so one of them can
  /// keep posting its own notification alongside ours.
  Future<List<Map<String, String>>> otherSmsApps() async {
    try {
      final List<dynamic>? raw =
          await _channel.invokeMethod<List<dynamic>>('otherSmsApps');
      if (raw == null) return const <Map<String, String>>[];
      return <Map<String, String>>[
        for (final dynamic row in raw)
          if (row is Map)
            <String, String>{
              'package': '${row['package'] ?? ''}',
              'label': '${row['label'] ?? row['package'] ?? ''}',
            },
      ];
    } on MissingPluginException {
      return const <Map<String, String>>[];
    } on PlatformException {
      return const <Map<String, String>>[];
    }
  }

  /// Open Android's notification settings for another app (usually an SMS app
  /// that is still allowed to alert).
  Future<bool> openAppNotificationSettings(String package) async {
    try {
      return await _channel.invokeMethod<bool>(
            'openAppNotificationSettings',
            <String, dynamic>{'package': package},
          ) ??
          false;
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

  /// Write [bytes] to a file the owner picks, and return the name they ended up
  /// with — or null if they backed out of the chooser.
  ///
  /// Cancellation is a null, not a throw. The screen has a branch that says
  /// "Cancelled. Nothing was written." and a person changing their mind is not an
  /// error worth a red box.
  ///
  /// A real failure rethrows as [PlatformException] carrying the platform's own
  /// sentence, because that is what the screen already knows how to show: the size
  /// cap and a refused location both arrive with wording written for the owner, and
  /// wrapping them in a private type would leave the screen printing a class name
  /// instead. A build with no channel at all gets the same treatment with a message
  /// that says the chooser is unreachable — "cancelled" there would be a lie.
  Future<String?> saveFile(String suggestedName, Uint8List bytes) async {
    try {
      return await _channel.invokeMethod<String>(
        'saveFile',
        <String, dynamic>{'suggestedName': suggestedName, 'bytes': bytes},
      );
    } on MissingPluginException {
      throw PlatformException(
        code: 'no_picker',
        message: 'This build has no file chooser. Nothing was written.',
      );
    }
  }

  /// Let the owner pick a file, and hand back its name and bytes — or null if they
  /// backed out.
  ///
  /// The native side refuses anything over 64 MB before reading it, and the message
  /// it sends says the limit in plain words: an out-of-memory kill on a phone that
  /// is already lost is the worst possible answer to "restore my data".
  Future<({String name, Uint8List bytes})?> openFile() async {
    final Map<Object?, Object?>? raw;
    try {
      raw = await _channel.invokeMethod<Map<Object?, Object?>>('openFile');
    } on MissingPluginException {
      throw PlatformException(
        code: 'no_picker',
        message: 'This build has no file chooser. Nothing here was changed.',
      );
    }
    if (raw == null) return null;
    final Object? data = raw['bytes'];
    if (data is! Uint8List) {
      // Android hands a ByteArray across the channel as a Uint8List; anything else
      // means the payload did not survive, and half a backup restored is worse
      // than none.
      throw PlatformException(
        code: 'read_failed',
        message: 'That file could not be read. Nothing here was changed.',
      );
    }
    return (name: '${raw['name'] ?? 'backup.sgrid'}', bytes: data);
  }

  List<DeviceSms> _decode(List<dynamic> rows) => rows
      .whereType<Map<dynamic, dynamic>>()
      .map(DeviceSms.fromMap)
      .where((DeviceSms s) => s.body.isNotEmpty)
      .toList(growable: false);
}
