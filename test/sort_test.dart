/// Tests for the inbox ordering algorithm.
///
/// The interesting property is not "does a pinned message sort first" — that is
/// one line of code. It is that `rankTier` (Dart, used for the detail panel) and
/// `rankSql` (SQLite, used to fill `messages.rank_tier`) are the *same rule*
/// written twice, and the inbox would silently reorder itself if they drifted.
/// The last group compares them over every seeded message.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sort.dart';
import 'package:smsgrid/src/data/store.dart';

const int kNow = 1800000000000; // fixed clock, 2027-01-15T08:00:00Z
const int kHour = 3600000;
const int kDay = 86400000;

RankSignals signal({
  int id = 1,
  int receivedAt = kNow - kHour,
  bool read = false,
  bool starred = false,
  String category = 'personal',
  int? codeExpiresAt,
  bool codeUsed = false,
  int? reminderDueAt,
  bool reminderPending = false,
  bool parcelOutForDelivery = false,
}) {
  return RankSignals(
    id: id,
    receivedAt: receivedAt,
    read: read,
    starred: starred,
    category: category,
    codeExpiresAt: codeExpiresAt,
    codeUsed: codeUsed,
    reminderDueAt: reminderDueAt,
    reminderPending: reminderPending,
    parcelOutForDelivery: parcelOutForDelivery,
  );
}

void main() {
  group('tiers', () {
    test('a star beats even a live code', () {
      final RankSignals s = signal(starred: true, codeExpiresAt: kNow + kHour);
      expect(rankTier(s, kNow), RankTier.pinned);
    });

    test('a live code is critical', () {
      expect(rankTier(signal(codeExpiresAt: kNow + 60000), kNow), RankTier.critical);
    });

    test('an expired code is not critical', () {
      final RankSignals s = signal(codeExpiresAt: kNow - 1, read: true);
      expect(rankTier(s, kNow), RankTier.normal);
    });

    test('a used code is not critical even while unexpired', () {
      final RankSignals s = signal(codeExpiresAt: kNow + kHour, codeUsed: true, read: true);
      expect(rankTier(s, kNow), RankTier.normal);
    });

    test('a bill due later today is critical, one due next week is not', () {
      expect(
        rankTier(signal(reminderDueAt: kNow + kHour, reminderPending: true), kNow),
        RankTier.critical,
      );
      expect(
        rankTier(
          signal(reminderDueAt: kNow + 5 * kDay, reminderPending: true, read: true),
          kNow,
        ),
        RankTier.normal,
      );
    });

    test('a recently missed bill is overdue, neither critical nor buried', () {
      // It used to stay "critical" forever, so a reminder ignored for a fortnight
      // outranked today's bill. It now has its own tier between the two.
      expect(
        rankTier(signal(reminderDueAt: kNow - 2 * kDay, reminderPending: true), kNow),
        RankTier.overdue,
      );
    });

    test('a bill missed more than ten days ago stops shouting', () {
      // Past the grace window it joins ordinary mail: ignoring something for two
      // weeks is a decision, and the list should respect it.
      expect(
        rankTier(signal(reminderDueAt: kNow - 30 * kDay, reminderPending: true), kNow),
        RankTier.unread,
      );
    });

    test('a bill due later today is still critical', () {
      expect(
        rankTier(signal(reminderDueAt: kNow + kHour, reminderPending: true), kNow),
        RankTier.critical,
      );
    });

    test('a settled bill is not critical', () {
      expect(
        rankTier(
          signal(reminderDueAt: kNow - kHour, reminderPending: false, read: true),
          kNow,
        ),
        RankTier.normal,
      );
    });

    test('a parcel out for delivery is critical', () {
      expect(rankTier(signal(parcelOutForDelivery: true), kNow), RankTier.critical);
    });

    test('unread sorts above read', () {
      expect(rankTier(signal(read: false), kNow), RankTier.unread);
      expect(rankTier(signal(read: true), kNow), RankTier.normal);
    });

    test('read marketing only sinks after a week', () {
      final RankSignals fresh = signal(
        read: true,
        category: 'promotion',
        receivedAt: kNow - 2 * kDay,
      );
      final RankSignals stale = signal(
        read: true,
        category: 'promotion',
        receivedAt: kNow - 8 * kDay,
      );
      expect(rankTier(fresh, kNow), RankTier.normal);
      expect(rankTier(stale, kNow), RankTier.noise);
    });

    test('unread marketing does not sink', () {
      final RankSignals s = signal(
        read: false,
        category: 'promotion',
        receivedAt: kNow - 30 * kDay,
      );
      expect(rankTier(s, kNow), RankTier.unread);
    });
  });

  group('comparator', () {
    test('is a total order: distinct rows never compare equal', () {
      final List<RankSignals> rows = <RankSignals>[
        signal(id: 1, receivedAt: kNow),
        signal(id: 2, receivedAt: kNow),
        signal(id: 3, receivedAt: kNow - kHour),
        signal(id: 4, receivedAt: kNow, starred: true),
      ];
      for (final RankSignals a in rows) {
        for (final RankSignals b in rows) {
          if (a.id == b.id) continue;
          expect(compareRank(a, b, kNow), isNot(0), reason: '${a.id} vs ${b.id}');
          expect(compareRank(a, b, kNow), -compareRank(b, a, kNow));
        }
      }
    });

    test('sorts pinned, then critical, then unread, then read', () {
      final List<RankSignals> rows = <RankSignals>[
        signal(id: 1, read: true, receivedAt: kNow - kHour),
        signal(id: 2, read: false, receivedAt: kNow - 2 * kHour),
        signal(id: 3, codeExpiresAt: kNow + kHour, read: true, receivedAt: kNow - 3 * kHour),
        signal(id: 4, starred: true, read: true, receivedAt: kNow - 4 * kHour),
      ];
      rows.sort((RankSignals a, RankSignals b) => compareRank(a, b, kNow));
      expect(rows.map((RankSignals r) => r.id), <int>[4, 3, 2, 1]);
    });

    test('inside a tier, newest first', () {
      final List<RankSignals> rows = <RankSignals>[
        signal(id: 1, read: true, receivedAt: kNow - 3 * kHour),
        signal(id: 2, read: true, receivedAt: kNow - kHour),
        signal(id: 3, read: true, receivedAt: kNow - 2 * kHour),
      ];
      rows.sort((RankSignals a, RankSignals b) => compareRank(a, b, kNow));
      expect(rows.map((RankSignals r) => r.id), <int>[2, 3, 1]);
    });
  });

  group('sql and dart agree', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('rank_tier matches rankTier for every seeded message', () async {
      final Store store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

      // A deliberately varied set: each case exercises a different branch of the
      // CASE, and several combine branches to catch ordering mistakes.
      final List<Map<String, Object?>> cases = <Map<String, Object?>>[
        <String, Object?>{
          'body': 'Your OTP is 482913 for login. Valid for 10 minutes.',
          'sender': 'VM-HDFCBANK',
          'ago': kHour,
          'read': false,
        },
        <String, Object?>{
          'body': 'Rs 500 debited from A/c XX1234. Avl Bal INR 9,000.',
          'sender': 'VM-HDFCBANK',
          'ago': 2 * kDay,
          'read': true,
        },
        <String, Object?>{
          'body': 'Big sale! FLAT 50% OFF today only. Shop now.',
          'sender': 'AD-MYNTRA',
          'ago': 9 * kDay,
          'read': true,
        },
        <String, Object?>{
          'body': 'Big sale! FLAT 50% OFF today only. Shop now.',
          'sender': 'AD-MYNTRA',
          'ago': kHour,
          'read': true,
        },
        <String, Object?>{
          'body': 'Your credit card bill of Rs 4,200 is due on 20 Jan 2027.',
          'sender': 'VM-HDFCBANK',
          'ago': 3 * kHour,
          'read': true,
        },
        <String, Object?>{
          'body': 'Your Amazon package with OTP 8842 will be delivered today.',
          'sender': 'AD-AMZNIN',
          'ago': 4 * kHour,
          'read': true,
        },
        <String, Object?>{
          'body': 'Reached home. Will call you after dinner.',
          'sender': '+919876543210',
          'ago': 5 * kHour,
          'read': false,
        },
      ];

      for (int i = 0; i < cases.length; i++) {
        final Map<String, Object?> c = cases[i];
        await store.ingest(
          externalId: 'case_$i',
          sender: c['sender']! as String,
          body: c['body']! as String,
          receivedAt: kNow - (c['ago']! as int),
          read: c['read']! as bool,
          engine: engine,
        );
      }
      // Star one message so the pinned branch is covered too.
      final List<Map<String, Object?>> rows = await store.db.query('messages', orderBy: 'id');
      await store.setStarred((rows.first['id']! as num).toInt(), true);

      final int now = DateTime.now().millisecondsSinceEpoch;
      await store.rerank(nowMs: now);

      final List<Map<String, Object?>> stored = await store.db.query('messages');
      expect(stored.length, cases.length);
      for (final Map<String, Object?> row in stored) {
        final RankSignals? signals = await store.signalsFor((row['id']! as num).toInt());
        expect(signals, isNotNull);
        expect(
          row['rank_tier'],
          rankTier(signals!, now),
          reason: 'SQL and Dart disagree for message ${row['id']}',
        );
      }
    });
  });

  group('the inbox and the tier agree about what is live', () {
    setUpAll(() {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    });

    test('a hidden or blocked message is in no list and in no critical count', () async {
      final Store store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;

      // Three messages that all want attention: a live code, a bill and a parcel
      // arriving. Two get hidden/blocked, one stays live.
      //
      // The code has to be *recent*: its expiry is derived from the message time
      // ("valid for 10 minutes"), so seeding it an hour ago would simply be an
      // expired code and the tier test would prove nothing.
      Future<void> seed(String id, String sender, String body, {int? agoMs}) =>
          store.ingest(
            externalId: id,
            sender: sender,
            body: body,
            receivedAt: now - (agoMs ?? kHour),
            engine: engine,
          );
      await seed('live', 'VM-HDFCBANK',
          'Your OTP is 482913 for login. Valid for 10 minutes.', agoMs: 60000);
      await seed('hidden', 'VM-HDFCBANK',
          'Your credit card bill of Rs 4,200 is due on 20 Jan 2027.');
      await seed('blocked', 'AD-SPAMMER',
          'Your OTP is 999111 for login. Valid for 10 minutes.', agoMs: 60000);
      await seed('parcel', 'AD-EKART',
          'Your Ekart shipment FMPC2041883210 is out for delivery today.');

      final List<Map<String, Object?>> all =
          await store.db.query('messages', orderBy: 'id');
      final int hiddenId = (all[1]['id']! as num).toInt();
      final int blockedId = (all[2]['id']! as num).toInt();
      await store.deleteMessage(hiddenId);
      await store.blockThread((all[2]['thread_id']! as num).toInt());

      await store.rerank(nowMs: now);

      final List<Map<String, Object?>> listed = await store.messages(limit: 50);
      final Set<Object?> listedIds =
          listed.map((Map<String, Object?> r) => r['id']).toSet();
      expect(listedIds, isNot(contains(hiddenId)));
      expect(listedIds, isNot(contains(blockedId)));

      // One live critical message (the parcel and the code are both live, the
      // parcel via the delivery branch), and two suppressed ones.
      final List<Map<String, Object?>> supressed = <Map<String, Object?>>[
        for (final Map<String, Object?> row in all)
          if ((row['id']! as num).toInt() == hiddenId ||
              (row['id']! as num).toInt() == blockedId)
            row,
      ];
      expect(supressed, hasLength(2));

      final List<Map<String, Object?>> stored =
          await store.db.query('messages', where: 'id IN (?, ?)',
              whereArgs: <Object?>[hiddenId, blockedId]);
      for (final Map<String, Object?> row in stored) {
        expect(row['rank_tier'], isNot(RankTier.critical),
            reason: 'a suppressed message must not hold the urgent tier');
      }

      // The header count and the list must describe the same two live rows: the code
      // and the parcel, both critical.
      expect(listed, hasLength(2), reason: 'the code and the parcel');
      expect(await store.criticalCount(), 2,
          reason: 'both live rows are critical, and neither suppressed row is counted');
    });
  });

  group('explanations', () {
    test('every tier explains itself in a sentence', () {
      for (final int tier in RankTier.all) {
        expect(kTierLabel[tier], isNotNull);
        expect(kTierDescription[tier], isNotNull);
      }
      expect(explainRank(signal(starred: true), kNow), contains('starred'));
      expect(explainRank(signal(codeExpiresAt: kNow + kHour), kNow), contains('code'));
    });
  });

  group('sender grouping', () {
    Map<String, Object?> row(String sender, int at) =>
        <String, Object?>{'sender': sender, 'received_at': at};

    test('a run from one sender becomes one group', () {
      final List<List<Map<String, Object?>>> groups = groupRunsBySender(
        <Map<String, Object?>>[row('A', 3), row('A', 2), row('A', 1)],
      );
      expect(groups, hasLength(1));
      expect(groups.single, hasLength(3), reason: 'newest first, all retained');
    });

    test('different senders are separate groups', () {
      final List<List<Map<String, Object?>>> groups = groupRunsBySender(
        <Map<String, Object?>>[row('A', 3), row('B', 2), row('A', 1)],
      );
      expect(groups, hasLength(3), reason: 'not a conversation across a gap');
    });

    test('a single message stays its own group', () {
      expect(groupRunsBySender(<Map<String, Object?>>[row('A', 1)]), hasLength(1));
    });

    test('an empty list is safe', () {
      expect(groupRunsBySender(<Map<String, Object?>>[]), isEmpty);
    });
  });
}
