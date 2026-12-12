// How many card_payments come from a message that only ASKS for money?
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/money.dart';

const String kCorpusPath = String.fromEnvironment(
  'CORPUS',
  defaultValue: '/home/ubuntu/projects/smsgrid-data/payload.json',
);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  test('reminder payments', () async {
    final Map<String, dynamic> payload =
        jsonDecode(File(kCorpusPath).readAsStringSync()) as Map<String, dynamic>;
    final List<dynamic> messages =
        (payload['tables'] as Map<String, dynamic>)['messages'] as List<dynamic>;

    final List<Map<String, Object?>> flagged = <Map<String, Object?>>[];
    double total = 0;
    for (final dynamic raw in messages) {
      final Map<String, dynamic> m = raw as Map<String, dynamic>;
      final String body = (m['body'] ?? '') as String;
      final int at = ((m['received_at'] as num?) ?? 0).toInt();
      final bool moneySaysNo = extractTransaction(body, nowMs: at) == null;
      final PaymentNotice? pay = paymentOf(body, nowMs: at);
      if (pay == null) continue;
      if (!moneySaysNo) continue;
      // paymentOf says repayment, money.dart says "not a movement".
      total += pay.amount;
      flagged.add(<String, Object?>{
        'sender': m['sender'],
        'amount': pay.amount,
        'card': pay.card.key,
        'source': pay.source,
        'body': body.replaceAll(RegExp(r'\s+'), ' '),
      });
    }
    stdout.writeln('@@FLAG@@ ${jsonEncode(<String, Object?>{
          'count': flagged.length,
          'total': total,
          'rows': flagged,
        })}');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
