/// Restoring the owner's card ledger must not leave one row holding two cards.
///
/// The defect as shipped in 1.8.0, measured on the owner's backup
/// (`smsgrid-data/payload.json`, all ten tables, 3,265 messages):
///
/// ```
/// icici ••5005   due= 95,818.62  paid= 77,600.00  out= 18,218.62
/// icici ••2000   due= 32,975.40  paid= 17,500.00  out= 15,475.40
/// icici ••null   due= 32,975.40  paid= 97,818.62  out=-64,843.22   <- "the bank owes me"
/// ```
///
/// A negative outstanding is not rounding. That row held ₹97,818.62 of payments
/// against ₹32,975.40 of debt, and the payments were not even all its own: 5005's
/// ₹95,818.62 bill and 2000's ₹32,975.40 bill had both been announced without a
/// card number and landed on it.
///
/// **The payload here is built, not copied.** The owner's own file stays where it
/// is; this reproduces its card tables row for row — same ids, same amounts, same
/// message bodies — so the test runs anywhere and fails on the same defect. The
/// bodies are verbatim from the backup. Real SQLite on a temp file, never
/// `inMemoryDatabasePath`: two stores are opened and compared, and that is the trap
/// that lets a restore test pass with its fix reverted.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';

int _seq = 0;

Future<Store> freshStore() async {
  final String path =
      '${Directory.systemTemp.path}/restore_card_${DateTime.now().microsecondsSinceEpoch}_${_seq++}.db';
  final Store store = await Store.open(path: path);
  addTearDown(() async {
    await store.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  });
  return store;
}

const int kNov = 1794000000000;
const int kOct = 1793000000000;

/// The owner's ICICI card rows: two real cards and the phantom that collected
/// their numberless messages.
Map<String, Object?> ownerCardPayload() {
  final List<Map<String, Object?>> cards = <Map<String, Object?>>[
    <String, Object?>{'id': 6, 'issuer': 'icici', 'last4': '2000', 'label': null, 'cycle_day': 20, 'created_at': kOct},
    <String, Object?>{'id': 7, 'issuer': 'icici', 'last4': '5005', 'label': null, 'cycle_day': 30, 'created_at': kOct},
    <String, Object?>{'id': 8, 'issuer': 'icici', 'last4': null, 'label': null, 'cycle_day': null, 'created_at': kOct},
  ];
  final List<Map<String, Object?>> messages = <Map<String, Object?>>[
    _msg(101, 'JD-KOTAKD-S',
        'Hi SRI, ICICI Credit card bill ready for credit card 5005. Total due '
        'Rs. 95,818.62 by 30-11-2026. Pay now: https://kotk.in/KOTAKD/IYH5Jm .T&C - Kotak'),
    _msg(102, 'JM-ICICIT-S',
        'Hi SRI, ICICI Credit card bill ready for credit card 2000. Total due '
        'Rs. 32,975.40 by 20-11-2026. Pay now: https://kotk.in/KOTAKD/x .T&C - Kotak'),
    _msg(103, 'JX-KOTAKB-S',
        'Bill of INR 95818.62 for ICICI Credit card has been generated. Pay 3 days '
        'before 30-Nov-2026 to avoid late charges. To pay your bill instantly, use '
        'the Kotak Bank App.'),
    _msg(104, 'BP-ICICIT-S',
        'ICICI Bank Credit Card XX5005 Statement is sent to vx*********xn@gmail.com. '
        'Total of Rs 39,536.55 or minimum of Rs 1,980.00 is due by 30-NOV-26.'),
    _msg(105, 'AX-ICICIT-S',
        'Payment of Rs 37,000.00 has been received on your ICICI Bank Credit Card '
        'XX5005 through Bharat Bill Payment System on 03-NOV-26.'),
    _msg(106, 'AX-ICICIT-S',
        'Payment of Rs 2,000.00 has been received on your ICICI Bank Credit Card '
        'XX2000 through Bharat Bill Payment System on 05-NOV-26.'),
    // The reminder that was booked as a repayment of its own bill.
    _msg(107, 'JX-KOTAKB-S',
        '30-Nov-2026 is the last day to pay ICICI Credit card bill of Rs. 95818.62. '
        'To pay your bill instantly, use the Kotak Bank App. Kindly ignore if '
        'already paid.'),
    _msg(108, 'JM-KOTAKB-S',
        'Hi SRI, ICICI Credit card bill payment of Rs. 2,000 was successful! '
        'T&C -Kotak811'),
  ];
  final List<Map<String, Object?>> bills = <Map<String, Object?>>[
    // The phantom holds 2000's bill, overwritten by 5005's numberless echo.
    <String, Object?>{
      'id': 5, 'card_id': 8, 'cycle_key': '2026-11', 'due_amount': 32975.40,
      'minimum_due': null, 'due_at': null, 'statement_at': kNov,
      'message_id': 103, 'updated_at': kNov,
    },
    <String, Object?>{
      'id': 6, 'card_id': 7, 'cycle_key': '2026-11', 'due_amount': 95818.62,
      'minimum_due': null, 'due_at': null, 'statement_at': kNov,
      'message_id': 101, 'updated_at': kNov,
    },
    <String, Object?>{
      'id': 9, 'card_id': 6, 'cycle_key': '2026-11', 'due_amount': 32975.40,
      'minimum_due': null, 'due_at': null, 'statement_at': kNov,
      'message_id': 102, 'updated_at': kNov,
    },
    <String, Object?>{
      'id': 12, 'card_id': 7, 'cycle_key': '2026-09', 'due_amount': 51527.95,
      'minimum_due': null, 'due_at': null, 'statement_at': kOct,
      'message_id': 104, 'updated_at': kOct,
    },
  ];
  final List<Map<String, Object?>> payments = <Map<String, Object?>>[
    _pay(201, 8, '2026-11', 95818.62, 107),
    _pay(202, 8, '2026-11', 2000.00, 108),
    _pay(203, 7, '2026-11', 37000.00, 105),
    _pay(204, 6, '2026-11', 2000.00, 106),
    // The same ₹2,000 payment, already counted on 2000 and repeated on the phantom
    // by a second announcement.
    _pay(205, 8, '2026-11', 2000.00, 106),
  ];
  // A message must belong to a thread (`thread_id` is NOT NULL), exactly as the
  // owner's backup has it: 678 threads for 3,265 messages.
  final Set<String> senders = messages
      .map((Map<String, Object?> m) => '${m['sender']}')
      .toSet();
  int thread = 1;
  final Map<String, int> threadOf = <String, int>{};
  final List<Map<String, Object?>> threads = <Map<String, Object?>>[];
  for (final String sender in senders) {
    threadOf[sender] = thread;
    threads.add(<String, Object?>{
      'id': thread,
      'address': sender,
      'name': null,
      'last_at': kNov,
      'category': 'transaction',
      'muted': 0,
      'archived': 0,
      'blocked': 0,
      'created_at': kNov,
    });
    thread++;
  }
  for (final Map<String, Object?> m in messages) {
    m['thread_id'] = threadOf['${m['sender']}'];
  }

  return <String, Object?>{
    'app': 'smsgrid',
    'schemaVersion': 12,
    'exportedAt': '2026-12-10T00:00:00.000Z',
    'tables': <String, Object?>{
      'threads': threads,
      'messages': messages,
      'cards': cards,
      'card_bills': bills,
      'card_payments': payments,
    },
    'settings': <Object?>[],
  };
}

Map<String, Object?> _msg(int id, String sender, String body) => <String, Object?>{
      'id': id,
      'external_id': 'restore_$id',
      'thread_id': null,
      'sender': sender,
      'body': body,
      'received_at': kNov,
      'direction': 'in',
      'sim': null,
      'category': 'transaction',
      'confidence': 0.9,
      'starred': 0,
      'read': 1,
      'archived': 0,
      'blocked': 0,
      'deleted': 0,
      'raw_meta': null,
      'created_at': kNov,
    };

Map<String, Object?> _pay(int id, int cardId, String cycle, double amount, int messageId) =>
    <String, Object?>{
      'id': id,
      'card_id': cardId,
      'cycle_key': cycle,
      'amount': amount,
      'paid_at': kNov,
      'source': 'card',
      'dedupe_key': 'restore_$id',
      'message_id': messageId,
      'balance': null,
      'balance_account': null,
      'cash_at': kNov,
      'cash_message_id': messageId,
    };

Future<List<Map<String, Object?>>> _cycles(Store store) => store.cardCycles();

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('restoring the owner\'s card ledger', () {
    test('a restore runs the repair, not just the version bump', () async {
      // This used to assert "no drawn row is negative". D3 made that unprovable:
      // numberless rows are no longer drawn at all, so the query hides the failure
      // instead of the repair preventing it — the test went green with the repair
      // removed. What the repair alone does is drop the phantom rows and the
      // reminder that was booked as a repayment, and that is what is asserted here.
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);

      final List<Map<String, Object?>> cards = await store.db.query('cards');
      expect(cards.where((Map<String, Object?> c) => '${c['last4'] ?? ''}'.isEmpty),
          isEmpty, reason: 'the repair folds or deletes every numberless row');

      final List<Map<String, Object?>> pays = await store.db.query('card_payments');
      expect(pays.map((Map<String, Object?> p) => (p['amount']! as num).toDouble()),
          isNot(contains(95818.62)),
          reason: 'the ₹95,818.62 "repayment" was a reminder and must be gone');
    });

    test('a restore keeps each named bill in its cycle', () async {
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);
      final List<Map<String, Object?>> rows = await _cycles(store);
      final Map<String, Object?> card5005 = rows.firstWhere(
          (Map<String, Object?> r) => r['issuer'] == 'icici' && r['last4'] == '5005');
      final Map<String, Object?> card2000 = rows.firstWhere(
          (Map<String, Object?> r) => r['issuer'] == 'icici' && r['last4'] == '2000');
      expect(card5005['due_amount'] as num?, 95818.62);
      expect(card2000['due_amount'] as num?, 32975.40,
          reason: '2000 keeps the bill the numberless echo was taken from');
    });

    test('a restore keeps one row per bill', () async {
      // Counts and amounts, never payload ids: restore allocates its own card ids,
      // so an assertion keyed on the file's ids passes whatever happened. This is
      // exactly the trap that let three of these tests go green with their fixes
      // reverted.
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);
      final List<Map<String, Object?>> bills = await store.db.query('card_bills');
      // 5005's 2026-11 and 2026-09 statements, and 2000's ₹32,975.40. The
      // numberless copy of 2000's bill is a restatement, not a fourth debt.
      expect(bills, hasLength(3),
          reason: 'one row per bill; the numberless echo is the same bill');
      final List<double> amounts = bills
          .map((Map<String, Object?> b) => (b['due_amount']! as num).toDouble())
          .toList()
        ..sort();
      expect(amounts, <double>[32975.40, 51527.95, 95818.62]);
    });

    test('a restore counts one repayment once', () async {
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);
      final List<Map<String, Object?>> pays = await store.db.rawQuery(
        "SELECT p.amount AS amount FROM card_payments p JOIN cards c ON c.id = p.card_id "
        "WHERE c.issuer = 'icici'",
      );
      // 5005's ₹37,000 and 2000's ₹2,000. The ₹2,000 on the numberless row is the
      // same payment seen twice, and the ₹95,818.62 "repayment" was a reminder —
      // neither may be counted.
      final List<double> amounts = pays
          .map((Map<String, Object?> r) => (r['amount']! as num).toDouble())
          .toList()
        ..sort();
      expect(amounts, <double>[2000.0, 37000.0],
          reason: 'two real repayments, and no reminder counted as one');
    });

    test('a restore leaves only the cards the owner holds', () async {
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);
      final List<Map<String, Object?>> cards =
          await store.db.query('cards', where: "issuer = 'icici'");
      expect(cards, hasLength(2),
          reason: 'two ICICI cards the owner actually holds, and nothing else');
      final int numberless = cards
          .where((Map<String, Object?> c) => '${c['last4'] ?? ''}'.isEmpty)
          .length;
      expect(numberless, 0,
          reason: 'a numberless row that kept nothing is residue and must go');
    });

    test('a restore keeps 5005 owing its own bill', () async {
      // The bill is real and the ₹95,818.62 "payment" of it was a reminder, so
      // after the repair 5005 still owes what it owed. What must never happen is
      // the shipd build's reading: 5005 looking settled because its own reminder
      // had been booked as a repayment on another row.
      final Store store = await freshStore();
      await store.restorePayload(ownerCardPayload(), replaceAll: true);
      final Map<String, Object?> row = (await _cycles(store)).firstWhere(
          (Map<String, Object?> r) => r['issuer'] == 'icici' && r['last4'] == '5005');
      expect(row['due_amount'] as num?, 95818.62);
      expect(outstandingOf(row), greaterThan(0),
          reason: 'a bill nobody has paid is not settled');
      expect(cardHeadline(row, kNov), isNot('Bill settled'));
    });

    test('a numberless row with impossible debt is not drawn at all', () async {
      // This used to assert the query flagged such a row. It now asserts the row is
      // not drawn: a debt that cannot exist is proof the row is not one card, and a
      // card we cannot name is not a card the owner holds. `unaccounted` is gone
      // from the query with it — the honest answer is not a different figure, it is
      // no tile.
      final Store store = await freshStore();
      await store.db.insert('cards', <String, Object?>{
        'id': 1,
        'issuer': 'icici',
        'last4': null,
        'label': null,
        'cycle_day': null,
        'created_at': kNov,
      });
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': 1,
        'cycle_key': '2026-11',
        'due_amount': 32975.40,
        'statement_at': kNov,
        'updated_at': kNov,
      });
      await store.db.insert('card_payments', <String, Object?>{
        'card_id': 1,
        'cycle_key': '2026-11',
        'amount': 97818.62,
        'paid_at': kNov,
        'source': 'card',
        'dedupe_key': 'k1',
        'cash_at': kNov,
      });
      expect(await _cycles(store), isEmpty,
          reason: 'a row with no number is not a card, whatever it holds');
    });
  });

  group('a card that is merely paid off', () {
    test('a repaid card is not unattributed', () async {
      final Store store = await freshStore();
      await store.db.insert('cards', <String, Object?>{
        'id': 1,
        'issuer': 'kotak',
        'last4': '7683',
        'label': null,
        'cycle_day': null,
        'created_at': kNov,
      });
      await store.db.insert('card_bills', <String, Object?>{
        'card_id': 1,
        'cycle_key': '2026-11',
        'due_amount': 6000.0,
        'statement_at': kNov,
        'updated_at': kNov,
      });
      await store.db.insert('card_payments', <String, Object?>{
        'card_id': 1,
        'cycle_key': '2026-11',
        'amount': 6000.0,
        'paid_at': kNov,
        'source': 'card',
        'dedupe_key': 'k2',
        'cash_at': kNov,
      });
      final List<Map<String, Object?>> rows = await _cycles(store);
      expect(cardIsUnaccounted(rows.single), isFalse,
          reason: 'paid in full is not the same as unaccounted');
      expect(outstandingOf(rows.single), 0.0);
      expect(cardHeadline(rows.single, kNov), anyOf('Bill settled', kAwaitsNextCycle));
    });
  });
}
