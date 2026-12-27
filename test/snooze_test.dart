/// Snooze: an alarm moved, and the due date left alone.
///
/// The distinction under test is the whole feature. `due_at` is when the money is
/// owed; `notify_at` is when the phone should say so. A snooze that wrote `due_at`
/// would make the Due tab quietly disagree with the bank about when a bill is due,
/// which is worse than not snoozing at all.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/snooze.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

/// 6 December 2026, 12:00 local. Local, because snooze answers in wall time.
final DateTime kNoon = DateTime(2026, 12, 6, 12);

String _dueIn(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}-${two(d.month)}-${d.year}';
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  group('snoozeUntil', () {
    test('an hour is an hour', () {
      final int now = kNoon.millisecondsSinceEpoch;
      expect(snoozeUntil(SnoozeChoice.inOneHour, now), now + 3600000);
    });

    test('this evening is 18:00 local when that is still ahead', () {
      final int got = snoozeUntil(SnoozeChoice.thisEvening, kNoon.millisecondsSinceEpoch);
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(got);
      expect(t.hour, 18);
      expect(t.day, 6);
      expect(t.isAfter(kNoon), isTrue);
    });

    test('this evening rolls to 20:00 when 18:00 has gone', () {
      final DateTime evening = DateTime(2026, 12, 6, 19, 30);
      final int got = snoozeUntil(SnoozeChoice.thisEvening, evening.millisecondsSinceEpoch);
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(got);
      expect(t.hour, 20);
      expect(t.day, 6);
    });

    test('this evening late at night is tomorrow morning, never the past', () {
      final DateTime late = DateTime(2026, 12, 6, 22, 15);
      final int got = snoozeUntil(SnoozeChoice.thisEvening, late.millisecondsSinceEpoch);
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(got);
      expect(t.isAfter(late), isTrue, reason: 'a snooze that fires at once is a trap');
      expect(t.day, 7);
      expect(t.hour, 9);
    });

    test('tomorrow morning is 09:00 the next day', () {
      final int got = snoozeUntil(SnoozeChoice.tomorrowMorning, kNoon.millisecondsSinceEpoch);
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(got);
      expect(t.day, 7);
      expect(t.hour, 9);
      expect(t.minute, 0);
    });

    test('tomorrow morning tapped at exactly 09:00 still means tomorrow', () {
      final DateTime nine = DateTime(2026, 12, 6, 9);
      final int got = snoozeUntil(SnoozeChoice.tomorrowMorning, nine.millisecondsSinceEpoch);
      final DateTime t = DateTime.fromMillisecondsSinceEpoch(got);
      expect(t.day, 7, reason: 'not today, even though 09:00 today equals now');
    });

    test('every choice is in the future, at every hour of the day', () {
      for (int hour = 0; hour < 24; hour++) {
        final DateTime now = DateTime(2026, 12, 6, hour, 30);
        for (final SnoozeChoice c in SnoozeChoice.values) {
          final int got = snoozeUntil(c, now.millisecondsSinceEpoch);
          expect(got, greaterThan(now.millisecondsSinceEpoch),
              reason: '$c at $hour:30 must be in the future');
        }
      }
    });
  });

  group('snoozeLabel', () {
    test('names the choice in the words the button shows', () {
      expect(snoozeLabel(SnoozeChoice.inOneHour), 'In an hour');
      expect(snoozeLabel(SnoozeChoice.thisEvening), 'This evening');
      expect(snoozeLabel(SnoozeChoice.tomorrowMorning), 'Tomorrow morning');
    });
  });

  group('snooze in the store', () {
    test('moves notify_at and leaves due_at and status alone', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_snooze');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/a.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      // A bill due in three days: a real reminder with an armed alarm.
      await s.ingest(
        externalId: 'sms_bill',
        sender: 'VM-HDFCBK',
        body: 'Your HDFC Bank Credit Card bill of Rs 4,286.00 is due on ${_dueIn(3)}. '
            'Pay now to avoid late fees.',
        receivedAt: now,
        engine: engine,
      );

      final List<Map<String, Object?>> before = await s.db.query('reminders');
      expect(before, isNotEmpty, reason: 'the fixture must produce a reminder first');
      final Map<String, Object?> row = before.single;
      final int id = (row['id']! as num).toInt();
      final int dueAt = (row['due_at']! as num).toInt();
      final int? notifyBefore = (row['notify_at'] as num?)?.toInt();
      expect(row['status'], 'pending');

      final int target = now + 7200000;
      expect(await s.snoozeReminder(id, target), isTrue);

      final Map<String, Object?> after =
          (await s.db.query('reminders', where: 'id = ?', whereArgs: <Object?>[id])).single;
      expect(after['notify_at'], target);
      expect(after['due_at'], dueAt, reason: 'the bill is still due when it was due');
      expect(after['status'], 'pending', reason: 'snoozing is not paying');
      expect(notifyBefore, isNot(target));
    });

    test('a reminder that is no longer pending is not resurrected', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_snooze2');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/b.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      await s.ingest(
        externalId: 'sms_bill2',
        sender: 'VM-HDFCBK',
        body: 'Your HDFC Bank Credit Card bill of Rs 1,000.00 is due on ${_dueIn(3)}.',
        receivedAt: now,
        engine: engine,
      );
      final int id = ((await s.db.query('reminders')).single['id']! as num).toInt();
      await s.db.update('reminders', <String, Object?>{'status': 'paid'},
          where: 'id = ?', whereArgs: <Object?>[id]);

      expect(await s.snoozeReminder(id, now + 60000), isFalse);
      final Map<String, Object?> row =
          (await s.db.query('reminders', where: 'id = ?', whereArgs: <Object?>[id])).single;
      expect(row['status'], 'paid');
    });

    test('nextAlarms lists what is actually armed, soonest first', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_alarms');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/c.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      for (final (String id, String days) in <(String, String)>[
        ('a', _dueIn(4)),
        ('b', _dueIn(2)),
        ('c', _dueIn(6)),
      ]) {
        await s.ingest(
          externalId: 'sms_$id',
          sender: 'VM-HDFCBK',
          body: 'Your HDFC Bank Credit Card bill of Rs 1,000.00 is due on $days.',
          receivedAt: now,
          engine: engine,
        );
      }

      final List<Map<String, Object?>> alarms = await s.nextAlarms(limit: 3);
      expect(alarms, isNotEmpty, reason: 'the fixtures must arm something');
      final List<int> times =
          alarms.map((Map<String, Object?> r) => (r['notify_at']! as num).toInt()).toList();
      final List<int> sorted = List<int>.from(times)..sort();
      expect(times, sorted, reason: 'soonest first, so the owner reads it in order');
      expect(await s.nextAlarms(limit: 1), hasLength(1));
    });

    test('nextAlarms excludes a muted sender, because nothing will ring', () async {
      final Directory dir = await Directory.systemTemp.createTemp('sgrid_alarms2');
      addTearDown(() => dir.delete(recursive: true));
      final Store s = await Store.open(path: '${dir.path}/d.db');
      addTearDown(s.close);
      final int now = DateTime.now().millisecondsSinceEpoch;

      await s.ingest(
        externalId: 'sms_m',
        sender: 'VM-HDFCBK',
        body: 'Your HDFC Bank Credit Card bill of Rs 1,000.00 is due on ${_dueIn(3)}.',
        receivedAt: now,
        engine: engine,
      );
      expect(await s.nextAlarms(), isNotEmpty);
      final int threadId =
          ((await s.db.query('threads')).single['id']! as num).toInt();
      await s.setThreadFlags(threadId, muted: true);
      expect(await s.nextAlarms(), isEmpty,
          reason: 'a muted sender has nothing armed, so the list must not claim it does');
    });
  });
}
