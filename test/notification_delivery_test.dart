/// Background ingest's job after the native-first change.
///
/// The receiver now posts the alert the instant an SMS lands
/// (Notifier.notifyArrival); the headless Dart engine must parse and store the
/// message, refresh the home-screen widget and re-arm reminder alarms — and
/// post **no** notification of its own, or every message would alert twice.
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
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_bg');
    addTearDown(() => dir.delete(recursive: true));
    final Store s = await Store.open(path: '${dir.path}/t.db');
    addTearDown(s.close);
    return s;
  }

  test('background ingest stores the parsed message and updates the widget without posting alerts',
      () async {
    final Store s = await tempStore();
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> widgetCalls = <Map<String, Object?>>[];
    final List<List<Map<String, Object?>>> syncCalls = <List<Map<String, Object?>>>[];
    int done = 0;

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
        <String, Object?>{
          'id': 'plain_1',
          'address': '+919840000000',
          'body': 'Dinner at 8?',
          'date': now,
        },
      ],
      sync: (List<Map<String, Object?>> alarms) async => syncCalls.add(alarms),
      updateWidget: (Map<String, Object?> w) async => widgetCalls.add(w),
      onDone: () => done++,
    );

    expect(done, 1);
    expect(await s.messageCount(), 2, reason: 'both arrivals are stored for the app');
    final List<Map<String, Object?>> codes = await s.db.query('codes');
    expect(codes, hasLength(1));
    expect(codes.single['code'], '482913',
        reason: 'the parser still extracts codes for the in-app OTP banner and widget');
    expect(widgetCalls, hasLength(1));
    expect(widgetCalls.single['code'], '482913',
        reason: 'home-screen widget update still runs in the background');
    expect(syncCalls, hasLength(1), reason: 'reminder alarms are re-armed');
  });

  test('a failure after parse still lets the caller settle, with the message already stored',
      () async {
    final Store s = await tempStore();
    final int now = DateTime.now().millisecondsSinceEpoch;
    int done = 0;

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
        sync: (List<Map<String, Object?>> _) async {},
        updateWidget: (Map<String, Object?> _) async => throw Exception('engine dropped'),
        onDone: () => done++,
      ),
      throwsException,
    );

    expect(await s.messageCount(), 1,
        reason: 'the SMS is stored before the widget update that failed');
    expect(done, 1, reason: 'onDone runs in finally so the engine is always released');
  });
}
