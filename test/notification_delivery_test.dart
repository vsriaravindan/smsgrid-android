/// Delivery of notification details that live outside the plain message text:
/// the code's expiry and copy metadata, and the fallback alert when background
/// parsing fails after the SMS queue was already drained.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/background.dart';
import 'package:smsgrid/src/data/store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String rulesJson;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    rulesJson = File('assets/rules.json').readAsStringSync();
  });

  Future<Store> tempStore() async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_notif');
    addTearDown(() => dir.delete(recursive: true));
    final Store s = await Store.open(path: '${dir.path}/t.db');
    addTearDown(s.close);
    return s;
  }

  test('a non-urgent code is still passed to the message alert for Copy code',
      () async {
    final Store s = await tempStore();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> codeCalls = <Map<String, Object?>>[];
    final List<Map<String, Object?>> msgCalls = <Map<String, Object?>>[];

    await runBackgroundIngestForTest(
      store: s,
      loadRules: () async => rulesJson,
      drain: () async => <Map<String, Object?>>[
        <String, Object?>{
          'id': 'otp_far',
          'address': 'VM-HDFCBK',
          'body': '482913 is your OTP for login. Valid for 30 minutes.',
          'date': now,
        },
      ],
      notifyCode: (Map<String, Object?> c) async => codeCalls.add(c),
      notifyMessage: (Map<String, Object?> c) async => msgCalls.add(c),
      sync: (List<Map<String, Object?>> _) async {},
      updateWidget: (Map<String, Object?> _) async {},
    );

    expect(codeCalls, isEmpty,
        reason: 'a 30-minute code does not belong in the urgent OTP channel');
    expect(msgCalls, hasLength(1));
    expect(msgCalls.single['code'], '482913');
    expect((msgCalls.single['expiresAt'] as int) > now, isTrue);
  });

  test('a failed first notification still alerts on fallback after drain',
      () async {
    final Store s = await tempStore();
    final int now = DateTime.now().millisecondsSinceEpoch;
    int attempts = 0;
    final List<Map<String, Object?>> calls = <Map<String, Object?>>[];

    await expectLater(
      runBackgroundIngestForTest(
        store: s,
        loadRules: () async => rulesJson,
        drain: () async => <Map<String, Object?>>[
          <String, Object?>{
            'id': 'plain',
            'address': '+919840000000',
            'body': 'Dinner at 8?',
            'date': now,
          },
        ],
        notifyCode: (Map<String, Object?> _) async {},
        notifyMessage: (Map<String, Object?> c) async {
          attempts++;
          calls.add(c);
          if (attempts == 1) throw Exception('engine dropped');
        },
        sync: (List<Map<String, Object?>> _) async {},
        updateWidget: (Map<String, Object?> _) async {},
      ),
      throwsException,
    );

    expect(attempts, 2,
        reason: 'the drained SMS must be alerted even when the first post fails');
    expect(calls.last['body'], 'Dinner at 8?');
  });
}
