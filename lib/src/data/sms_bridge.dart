/// Bridge to the native Android SMS inbox.
///
/// The native side (`MainActivity.kt`) does one thing: query
/// `content://sms/inbox` and return rows. Everything else — classification,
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
        <String, dynamic>{'limit': limit, if (since != null) 'since': since},
      );
      if (rows == null) return const <DeviceSms>[];
      return rows
          .whereType<Map<dynamic, dynamic>>()
          .map(DeviceSms.fromMap)
          .toList(growable: false);
    } on PlatformException catch (error) {
      if (error.code == 'no_permission') {
        throw SmsPermissionException(error.message ?? 'SMS permission was not granted');
      }
      rethrow;
    }
  }

  /// How many inbox messages the device reports, without reading their bodies.
  Future<int> countInbox() async {
    try {
      final int? count = await _channel.invokeMethod<int>('countInbox');
      return count ?? 0;
    } on PlatformException catch (error) {
      if (error.code == 'no_permission') {
        throw SmsPermissionException(error.message ?? 'SMS permission was not granted');
      }
      rethrow;
    }
  }
}
