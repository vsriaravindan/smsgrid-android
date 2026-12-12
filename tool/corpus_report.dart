// Corpus harness — measures the real Dart pipeline over the owner's actual
// backup, not a summary of it.
//
// Run: flutter test tool/corpus_report.dart --dart-define=CORPUS=../smsgrid-data/payload.json
//      (or just `flutter test tool/corpus_report.dart` — the path is resolved
//      relative to the repo by default).
//
// This is deliberately NOT a *_test.dart file: `flutter test` must not run it,
// because it takes ~a minute and its numbers move with the corpus.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sort.dart';
import 'package:smsgrid/src/data/store.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('corpus report', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        ((payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>);
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

    final String dbPath =
        '${Directory.systemTemp.path}/corpus_${DateTime.now().microsecondsSinceEpoch}.db';
    final Store store = await Store.open(path: dbPath);

    final Stopwatch watch = Stopwatch()..start();
    int ingested = 0;
    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      final bool ok = await store.ingest(
        externalId: 'corpus_${m['id']}',
        sender: (m['sender'] ?? '') as String,
        body: (m['body'] ?? '') as String,
        receivedAt: ((m['received_at'] as num?) ?? 0).toInt(),
        direction: ((m['direction'] ?? 'in') as String),
        read: ((m['read'] as num?) ?? 0) != 0,
        engine: engine,
      );
      if (ok) ingested++;
    }
    watch.stop();

    // The corpus is history: every code in it expired long ago. So the report
    // gives two clocks — the export time (what the owner's phone would show
    // today) and a clock one minute after the newest message (what a live inbox
    // looks like).
    final int newest = messages
        .map((dynamic m) => ((m as Map<String, dynamic>)['received_at'] as num).toInt())
        .reduce((int a, int b) => a > b ? a : b);
    final int liveClock = newest + 60000;

    final Map<String, Object?> report = <String, Object?>{};
    report['ingested'] = ingested;
    report['messages'] = messages.length;
    report['seconds'] = watch.elapsedMilliseconds / 1000;

    final List<Map<String, Object?>> threads =
        await store.db.query('threads', columns: <String>['id', 'address']);
    report['threads'] = threads.length;

    // Thread count the corpus *would* have under one key per sender, for context.
    final Set<String> distinctSenders =
        messages.map((dynamic m) => ((m as Map<String, dynamic>)['sender'] as String)).toSet();
    report['distinct_senders'] = distinctSenders.length;

    for (final String mode in <String>['smart', 'newest']) {
      await store.rerank(nowMs: liveClock);
      final List<Map<String, Object?>> rows =
          await store.messages(mode: mode, limit: 100000);
      final Map<int, int> tiers = <int, int>{};
      for (final Map<String, Object?> r in rows) {
        final int t = ((r['rank_tier'] as num?) ?? -1).toInt();
        tiers[t] = (tiers[t] ?? 0) + 1;
      }
      report['tiers_$mode'] = tiers.map((int k, int v) => MapEntry('$k', v));
      report['critical_$mode'] = await store.criticalCount();
      if (mode == 'smart') {
        // A live OTP must be at the very top of the smart order.
        report['top_5_smart'] = rows
            .take(5)
            .map((Map<String, Object?> r) => <String, Object?>{
                  'tier': r['rank_tier'],
                  'sender': r['sender'],
                  'body': '${r['body']}'.substring(0, '${r['body']}'.length.clamp(0, 60)),
                })
            .toList();
      }
    }

    // Codes: how many messages carry one, and how many of those rank critical.
    final int codeMessages = (await store.db.rawQuery(
      'SELECT COUNT(DISTINCT message_id) AS n FROM codes',
    )).first['n']! as int;
    report['code_messages'] = codeMessages;
    await store.rerank(nowMs: liveClock);
    final int liveCriticalCodes = (await store.db.rawQuery('''
      SELECT COUNT(DISTINCT m.id) AS n FROM messages m
        JOIN codes c ON c.message_id = m.id
       WHERE m.rank_tier = 1
    ''')).first['n']! as int;
    report['live_otp_critical'] = liveCriticalCodes;

    // The corpus is a log of the past, so at *any* single clock every code in it
    // has expired — that 0 says nothing about whether the ranker works. The
    // honest question is per message: one second after this code arrived, did the
    // ranker put it in the critical tier? One second, not one minute: the owner's
    // banks send 45-second and 60-second codes, and probing at +60s asks about a
    // code that has already died — which measures the probe, not the ranker.
    int wouldRank = 0;
    final List<String> notRanking = <String>[];
    final List<Map<String, Object?>> codeRows = await store.db.rawQuery('''
      SELECT m.id AS id, m.sender AS sender, m.body AS body, m.received_at AS received_at
        FROM messages m JOIN codes c ON c.message_id = m.id
       GROUP BY m.id
    ''');
    for (final Map<String, Object?> row in codeRows) {
      final int at = ((row['received_at'] as num?) ?? 0).toInt();
      await store.db.rawUpdate(
        'UPDATE messages SET rank_tier = $rankSql',
        <Object?>[at + 1000, at + 1000, at + 1000, at + 1000,
                   at + 1000, at + 1000, at + 1000],
      );
      final List<Map<String, Object?>> got = await store.db.query(
        'messages',
        columns: <String>['rank_tier'],
        where: 'id = ?',
        whereArgs: <Object?>[row['id']],
      );
      if ((got.first['rank_tier'] as num?)?.toInt() == 1) {
        wouldRank++;
      } else {
        notRanking.add('${row['sender']} @$at');
      }
    }
    report['codes_that_rank_critical_at_arrival'] = wouldRank;
    report['codes_total_messages'] = codeRows.length;
    // Anything that did NOT rank is listed with its sender, so a real gap is
    // visible rather than averaged away.
    report['codes_not_ranking_sample'] = notRanking.take(12).toList();
    report['codes_not_ranking_count'] = notRanking.length;

    // Category distribution, and bank messages sitting in spam/promotion.
    final List<Map<String, Object?>> cats = await store.db.rawQuery(
      'SELECT category, COUNT(*) AS n FROM messages GROUP BY category',
    );
    report['categories'] =
        <String, Object?>{for (final Map<String, Object?> r in cats) '${r['category']}': r['n']};
    report['bank_in_spam'] = (await store.db.rawQuery('''
      SELECT COUNT(*) AS n FROM messages
       WHERE category = 'spam' AND (
         sender LIKE '%SLCBNK%' OR sender LIKE '%INDBNK%' OR sender LIKE '%EQUTAS%'
         OR sender LIKE '%KOTAK%' OR sender LIKE '%ICICIT%' OR sender LIKE '%RBLBNK%'
         OR sender LIKE '%SBMIND%' OR sender LIKE '%CIBILA%' OR sender LIKE '%HDFC%'
         OR sender LIKE '%SBIN%' OR sender LIKE '%AXIS%' OR sender LIKE '%IDFC%')
    ''')).first['n']! as int;
    report['bank_in_promotion'] = (await store.db.rawQuery('''
      SELECT COUNT(*) AS n FROM messages
       WHERE category = 'promotion' AND (
         sender LIKE '%SLCBNK%' OR sender LIKE '%INDBNK%' OR sender LIKE '%EQUTAS%'
         OR sender LIKE '%KOTAK%' OR sender LIKE '%ICICIT%' OR sender LIKE '%RBLBNK%'
         OR sender LIKE '%SBMIND%' OR sender LIKE '%CIBILA%' OR sender LIKE '%HDFC%'
         OR sender LIKE '%SBIN%' OR sender LIKE '%AXIS%' OR sender LIKE '%IDFC%')
    ''')).first['n']! as int;

    // Security alerts: the fraud warnings that must never be spam.
    final int securityTotal = (await store.db.rawQuery('''
      SELECT COUNT(*) AS n FROM messages
       WHERE lower(body) LIKE '%wrong mpin%' OR lower(body) LIKE '%password changed%'
          OR lower(body) LIKE '%new device%' OR lower(body) LIKE '%card blocked%'
          OR lower(body) LIKE '%beneficiary addition%'
    ''')).first['n']! as int;
    final int securityInSpam = (await store.db.rawQuery('''
      SELECT COUNT(*) AS n FROM messages
       WHERE category = 'spam' AND (
         lower(body) LIKE '%wrong mpin%' OR lower(body) LIKE '%password changed%'
         OR lower(body) LIKE '%new device%' OR lower(body) LIKE '%card blocked%'
         OR lower(body) LIKE '%beneficiary addition%')
    ''')).first['n']! as int;
    report['security_alerts_total'] = securityTotal;
    report['security_alerts_in_spam'] = securityInSpam;

    // Accounts: rows carrying a tail, and how many can name their bank.
    final Map<String, Object?> accountReport = <String, Object?>{};
    final List<Map<String, Object?>> cols =
        await store.db.rawQuery('PRAGMA table_info(transactions)');
    final bool hasBank = cols.any((Map<String, Object?> c) => c['name'] == 'bank');
    accountReport['bank_column'] = hasBank;
    final int withTail = (await store.db.rawQuery(
      "SELECT COUNT(*) AS n FROM transactions WHERE COALESCE(account,'') <> ''",
    )).first['n']! as int;
    accountReport['rows_with_tail'] = withTail;
    if (hasBank) {
      accountReport['rows_with_bank'] = (await store.db.rawQuery(
        "SELECT COUNT(*) AS n FROM transactions WHERE COALESCE(account,'') <> '' AND COALESCE(bank,'') <> ''",
      )).first['n']! as int;
      report['account_labels'] = (await store.latestBalances(limit: 20))
          .map((Map<String, Object?> r) => <String, Object?>{
                'account': r['account'],
                'bank': r['bank'],
                'label': r['label'],
              })
          .toList();
    }

    // One personal number's history: does it come back whole?
    final Map<String, Object?> personal = <String, Object?>{};
    final List<Map<String, Object?>> variants = await store.db.rawQuery('''
      SELECT sender, COUNT(*) AS n FROM messages
       WHERE sender NOT GLOB '*[A-Za-z]*' AND length(replace(replace(sender,'+',''),'-','')) = 12
       GROUP BY sender ORDER BY n DESC LIMIT 1
    ''');
    if (variants.isNotEmpty) {
      final String sender = variants.first['sender']! as String;
      final String digits = sender.replaceAll(RegExp(r'[^0-9]'), '');
      final String bare = digits.length > 10 ? digits.substring(digits.length - 10) : digits;
      personal['probe_sender'] = sender;
      personal['rows_total'] = (await store.db.rawQuery(
        'SELECT COUNT(*) AS n FROM messages WHERE replace(replace(sender, \'+\', \'\'), \'-\', \'\') LIKE ?',
        <Object?>['%$bare'],
      )).first['n'];
      personal['rows_via_conversation'] =
          (await store.messagesFromSender(sender)).length;
      personal['rows_by_bare_number'] =
          (await store.messagesFromSender(bare)).length;
    }
    report['personal_number_probe'] = personal;
    report['accounts'] = accountReport;

    // Conversations per thread, worst offenders — before/after grouping.
    final List<Map<String, Object?>> perThread = await store.db.rawQuery('''
      SELECT m.sender AS sender, COUNT(*) AS n FROM messages m
       GROUP BY m.sender ORDER BY n DESC LIMIT 3
    ''');
    report['busiest_senders'] =
        perThread.map((Map<String, Object?> r) => '${r['sender']}:${r['n']}').toList();

    final String out =
        Platform.environment['CORPUS_OUT'] ?? '/home/ubuntu/projects/smsgrid-data/corpus-report.json';
    File(out).writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(<String, Object?>{'report': report}),
    );
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
    await store.close();
  }, timeout: const Timeout(Duration(minutes: 10)));
}
