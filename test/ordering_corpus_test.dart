/// "u sorted almost good" — what the ordering actually did wrong.
///
/// The owner said that while the app was on `newest`, not on the smart order, so
/// the ranking they judged was the one that does no ranking at all. Two real
/// defects were measured behind the comment:
///
///  1. **A live code never reached the top** on their install, because a code only
///     exists as a `codes` row and `extractCodes` refused to create one for any
///     message the classifier called spam. 272 of 3,265 messages carried a code
///     and 0 ranked critical.
///  2. **A stale parcel outranked a live code forever.** Three "out for delivery"
///     messages in their corpus were 178, 179 and 205 days old and still held the
///     top tier, because nothing bounded how long that status counts.
///
/// `sort_mode` being honoured is pinned here too: a setting the app reads but does
/// not act on is the defect the owner was describing.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sort.dart';
import 'package:smsgrid/src/data/store.dart';

const int kHour = 3600000;
const int kDay = 86400000;

/// A fixed clock, so nothing in this file depends on when it runs.
const int kNow = 1800000000000;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

  Future<Store> store(String tag) async {
    final Directory dir = await Directory.systemTemp.createTemp('sort_$tag');
    addTearDown(() => dir.delete(recursive: true));
    final Store s = await Store.open(path: '${dir.path}/s.db');
    addTearDown(s.close);
    return s;
  }

  group('a live code is at the top', () {
    test('a code that has not expired ranks critical', () async {
      final Store s = await store('live');
      await s.ingest(
        externalId: 'otp',
        sender: 'JM-RBLINF-S',
        body: '259986 is the OTP for authentication on RBL MyCard mobile app. DO NOT SHARE OTP WITH ANYONE',
        receivedAt: kNow - 2 * 60000,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);
      final List<Map<String, Object?>> rows = await s.messages(mode: 'smart', limit: 10);
      expect(rows.single['rank_tier'], RankTier.critical);
      expect(await s.criticalCount(), 1);
    });

    test('an expired code does not', () async {
      final Store s = await store('expired');
      // "Valid for 5 minutes" arrived an hour ago.
      await s.ingest(
        externalId: 'otp_old',
        sender: 'JM-RBLINF-S',
        body: '259986 is the OTP for authentication on RBL MyCard mobile app. Valid for 5 minutes.',
        receivedAt: kNow - kHour,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);
      final List<Map<String, Object?>> rows = await s.messages(mode: 'smart', limit: 10);
      expect(rows.single['rank_tier'], isNot(RankTier.critical),
          reason: 'a code the owner can no longer type is not urgent');
    });

    test('a code the owner already used does not', () async {
      final Store s = await store('used');
      await s.ingest(
        externalId: 'otp_used',
        sender: 'JM-RBLINF-S',
        body: '259986 is the OTP for authentication on RBL MyCard mobile app.',
        receivedAt: kNow - 2 * 60000,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);
      expect((await s.messages(mode: 'smart', limit: 10)).single['rank_tier'],
          RankTier.critical);

      // Copying it marks it used, and the tier must follow immediately.
      final Map<String, Object?> code = (await s.db.query('codes')).single;
      await s.markCodeUsed((code['id']! as num).toInt());
      final List<Map<String, Object?>> after = await s.messages(mode: 'smart', limit: 10);
      expect(after.single['rank_tier'], isNot(RankTier.critical),
          reason: 'a code that has been typed is no longer waiting for anything');
      expect(await s.criticalCount(), 0);
    });

    test('a live code outranks a stale out-for-delivery parcel', () async {
      final Store s = await store('parcel');
      // The parcel is one of the real ones: 178 days old, status still
      // out_for_delivery, and before the fix it held the top tier permanently.
      await s.ingest(
        externalId: 'parcel',
        sender: 'VA-INPOST-G',
        body: 'Item: AM003433221IN is out for delivery. Delivery will be attempted by today.',
        receivedAt: kNow - 178 * kDay,
        engine: engine,
      );
      await s.ingest(
        externalId: 'otp',
        sender: 'JM-RBLINF-S',
        body: '259986 is the OTP for authentication on RBL MyCard mobile app.',
        receivedAt: kNow - 60000,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);

      final List<Map<String, Object?>> rows = await s.messages(mode: 'smart', limit: 10);
      expect(rows.first['sender'], 'JM-RBLINF-S',
          reason: 'the live code must be the first thing the owner sees');
      final Map<String, Object?> parcel =
          rows.firstWhere((Map<String, Object?> r) => r['sender'] == 'VA-INPOST-G');
      expect(parcel['rank_tier'], isNot(RankTier.critical),
          reason: 'a five-month-old delivery notice is not something to act on today');
    });

    test('a parcel from this morning still counts', () async {
      // The control: bounding the age must not stop a genuinely live parcel.
      final Store s = await store('parcel_live');
      await s.ingest(
        externalId: 'parcel_today',
        sender: 'VA-INPOST-G',
        // A courier's own body shape, word for word the one in the corpus: the
        // extractor reads "out for delivery" from this phrasing, and a paraphrase
        // that says "will be delivered" is a *delivered* notice, not an out-for-
        // delivery one — which is why this test was red before it was right.
        body: 'Item: AM003433221IN is out for delivery. Delivery will be attempted by '
            '- PONKALA  P (BEAT_12) - on 2026-06-17 - IndiaPost',
        receivedAt: kNow - 3 * kHour,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);
      expect((await s.messages(mode: 'smart', limit: 10)).single['rank_tier'],
          RankTier.critical);
    });

    test('the parcel bound is two days, not a guess', () {
      // Named in one place so the SQL and the Dart agree; the parity test is what
      // proves they do.
      expect(kParcelLiveMs, 2 * kDay);
    });
  });

  group('sort_mode is honoured', () {
    test('newest orders by the clock and ignores the tier', () async {
      final Store s = await store('newest');
      await s.ingest(
        externalId: 'old_otp',
        sender: 'JM-RBLINF-S',
        body: '259986 is the OTP for authentication on RBL MyCard mobile app.',
        receivedAt: kNow - 2 * 60000,
        engine: engine,
      );
      await s.ingest(
        externalId: 'new_promo',
        sender: 'AX-MOBIKW-P',
        body: 'KwikCashbackFest: Up to Rs.100 assured cashback on credit card payments.',
        receivedAt: kNow - 30000,
        engine: engine,
      );
      await s.rerank(nowMs: kNow);

      final List<Map<String, Object?>> newest = await s.messages(mode: 'newest', limit: 10);
      expect(newest.first['sender'], 'AX-MOBIKW-P',
          reason: 'newest is plain reverse chronology, whatever the tier says');
      final List<Map<String, Object?>> smart = await s.messages(mode: 'smart', limit: 10);
      expect(smart.first['sender'], 'JM-RBLINF-S',
          reason: 'smart puts the live code above a marketing blast');
    });

    test('the two modes return the same rows, in a different order', () async {
      // A mode that quietly filtered anything would look like a sort bug.
      final Store s = await store('same_rows');
      for (int i = 0; i < 5; i++) {
        await s.ingest(
          externalId: 'm$i',
          sender: i.isEven ? 'AD-MYNTRA' : 'VM-HDFCBANK',
          body: i.isEven ? 'SALE! FLAT 50% OFF today only.' : 'Rs 100 debited from A/c XX1234.',
          receivedAt: kNow - i * kHour,
          engine: engine,
        );
      }
      await s.rerank(nowMs: kNow);
      final Set<Object?> a =
          (await s.messages(mode: 'smart', limit: 10)).map((Map<String, Object?> r) => r['id']).toSet();
      final Set<Object?> b =
          (await s.messages(mode: 'newest', limit: 10)).map((Map<String, Object?> r) => r['id']).toSet();
      expect(a, b);
    });
  });
}
