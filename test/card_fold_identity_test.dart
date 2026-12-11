/// Round six: the fold decides by the movement, not by a pair of rows.
///
/// Round five's gate blocked on four defects that were all one class: a decision
/// taken by comparing two rows instead of by asking what the movement was. Two
/// accounts printing the same balance are two movements; the same balance on the same
/// account, with nothing in between, is one; a bank that re-sends its alert after
/// another payment of the same amount is announcing the first one again.
///
/// Every case here is on its own temp-file database. `inMemoryDatabasePath` is one
/// shared database per process, so a regression test written on it can pass with the
/// bug restored — that has happened in this repo twice.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;
const int kDay = 86400000;
int h(num n) => (n * 3600000).round();
int d(int n) => n * kDay;

/// 8 December 2026, 08:00 UTC — the issuer's morning batch.
const int kMorning = 1796630400000;

const String kBill =
    'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
    'Due date 25-12-2026.';

/// A store on a database nobody else has, with the card already known by a bill.
Future<Store> fresh() async {
  final String dir = Directory.systemTemp.createTempSync('w12_').path;
  final Store s = await Store.open(path: '$dir/db.sqlite');
  addTearDown(() async {
    await s.close();
    try {
      Directory(dir).deleteSync(recursive: true);
    } catch (_) {}
  });
  await s.ingest(
    externalId: 'bill',
    sender: 'AD-ICICIB',
    body: kBill,
    receivedAt: kMorning - kDay,
    engine: engine,
  );
  return s;
}

/// The bank's debit: money left a named account and it printed where it landed.
String bankPay(String amount, {String? balance, String acct = 'XX4321'}) =>
    'Rs $amount debited from A/c $acct towards ICICI Credit Card payment.'
    '${balance == null ? '' : ' Avl Bal INR $balance.'}';

/// The issuer's confirmation: it prints the card's books, never a bank balance.
String cardPay(String amount) =>
    'Payment of Rs $amount received on your ICICI Credit Card XX5005. Thank you.';

Future<void> send(Store s, String id, String sender, String body, int at) =>
    s.ingest(externalId: id, sender: sender, body: body, receivedAt: at, engine: engine);

/// The four numbers an owner can see at once: hero, tile, the drill-down list and
/// the header above it. Every test asserts all four, because the history of this
/// defect is two screens disagreeing about one movement.
Future<
    ({
      int rows,
      double hero,
      double tile,
      int listRows,
      double listSum,
      int hdrCount,
      double hdrTotal,
    })> books(Store s, {int? sinceMs}) async {
  final Map<String, Object?> summary = await s.ledgerSummary(sinceMs: sinceMs);
  final List<Map<String, Object?>> list =
      await s.transactionsOfKind('card_payment', sinceMs: sinceMs);
  final ({int count, double total}) hdr =
      await s.movementTotals('card_payment', sinceMs: sinceMs);
  return (
    rows: (await s.db.query('card_payments')).length,
    hero: (summary['cash_net'] as num).toDouble(),
    tile: (summary['card_payments'] as num).toDouble(),
    listRows: list.length,
    listSum: list.fold<double>(
        0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble()),
    hdrCount: hdr.count,
    hdrTotal: hdr.total,
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  // ===========================================================================
  // D1 — a payment's identity is the account AND the balance, never the balance.
  // ===========================================================================
  group('D1 two accounts printing the same balance', () {
    test('two accounts, same printed balance, same amount: two movements', () async {
      final Store s = await fresh();
      await send(s, 'a1', 'VM-ICICIB',
          bankPay('6,000.00', balance: '44,000', acct: 'XX4321'), kMorning);
      await send(s, 'a2', 'VM-ICICIB',
          bankPay('6,000.00', balance: '44,000', acct: 'XX9999'), kMorning + h(2));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2,
          reason: 'two accounts each printed 44,000; that is two positions, not one');
      expect(b.hero, -12000.0, reason: '₹12,000 left the owner\'s two banks');
      expect(b.tile, 12000.0);
      expect(b.listRows, 2);
      expect(b.listSum, b.tile);
      expect(b.hdrCount, 2);
      expect(b.hdrTotal, b.tile);
    });

    test('one account repeating the same balance is still one movement', () async {
      // The other half of the rule. Dropping the balance test entirely would pass the
      // case above and double every ordinary re-sent alert.
      final Store s = await fresh();
      await send(s, 'a1', 'VM-ICICIB',
          bankPay('6,000.00', balance: '44,000', acct: 'XX4321'), kMorning);
      await send(s, 'a2', 'VM-ICICIB',
          bankPay('6,000.00', balance: '44,000', acct: 'XX4321'), kMorning + h(2));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 1, reason: 'one account, one position, one movement');
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0);
    });

    test('two accounts at different balances are two, as they always were', () async {
      final Store s = await fresh();
      await send(s, 'a1', 'VM-ICICIB',
          bankPay('6,000.00', balance: '44,000', acct: 'XX4321'), kMorning);
      await send(s, 'a2', 'VM-ICICIB',
          bankPay('6,000.00', balance: '31,000', acct: 'XX9999'), kMorning + h(2));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2, reason: 'the control: the balance test alone already decided this');
      expect(b.hero, -12000.0);
    });

    test('three accounts, one balance, three movements', () async {
      // The next case in the family: the rule has to hold for N, not for two.
      final Store s = await fresh();
      for (final (String acct, int at) in <(String, int)>[
        ('XX1111', 0),
        ('XX2222', 2),
        ('XX3333', 4),
      ]) {
        await send(s, 'a$acct', 'VM-HDFCBK',
            'Rs 6,000.00 debited from A/c $acct towards ICICI Credit Card payment.'
            ' Avl Bal INR 44,000.', kMorning + h(at));
      }

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 3, reason: 'three banks, three positions, three movements');
      expect(b.hero, -18000.0);
      expect(b.tile, 18000.0);
    });

    test('a card-side echo quoting the balance does not claim an account', () async {
      // The digest names the card, "ICICI Credit Card XX5005", and quotes the
      // account's running balance. Reading that tail as an account number made one
      // movement look like two positions.
      final Store s = await fresh();
      await send(s, 'p1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'digest', 'VM-ICICIB',
          'Txn summary: Rs 6,000.00 paid towards ICICI Credit Card XX5005 on 08-12-26. '
          'Avl Bal INR 44,000.', kMorning + h(3));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 1, reason: 'one payment, said twice by the same bank');
      expect(b.hero, -6000.0, reason: 'the digest moved no money');
      expect(b.tile, 6000.0);
    });

    test('a repeat after a coffee is still one payment, at the coffee-adjusted number',
        () async {
      // P7 on round five's probe list: pre-existing, and the same class. The bank
      // repeats the payment after a ₹500 coffee, so the balance is 43,500 and not the
      // 44,000 the payment left. Comparing numbers alone declared a second payment.
      final Store s = await fresh();
      await send(s, 'p1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'coffee', 'VM-ICICIB',
          'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 43,500.',
          kMorning + h(2));
      await send(s, 'digest', 'VM-ICICIB',
          'Txn summary: Rs 6,000.00 paid towards ICICI Credit Card XX5005 on 08-12-26. '
          'Avl Bal INR 43,500.', kMorning + h(5));
      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 1, reason: 'one payment; the coffee moved the balance, not the card');
      expect(b.hero, -6500.0, reason: 'the payment and the coffee, and nothing twice');
      expect(b.tile, 6000.0, reason: 'the card was paid once');

      // The row's stored evidence is the *account's* number and the account it left.
      // The echo quotes 43,500 under the card's name; letting that overwrite the row
      // would judge the next real payment against a figure no bank printed for this
      // movement, and would relabel the movement's bank account as a card.
      final Map<String, Object?> row =
          (await s.db.query('card_payments', orderBy: 'id')).first;
      expect(row['balance'], 44000.0,
          reason: 'the balance the money actually left with, not the echo\'s running total');
      expect(row['balance_account'], 'XX4321',
          reason: 'the account that paid, never the card tail the digest names');
    });
  });

  // ===========================================================================
  // D3 — a matching balance on ANY row is a sighting of that row.
  // ===========================================================================
  group('D3 a re-sent debit after another payment of the same amount', () {
    test('the older movement re-sent after a second payment is not a third', () async {
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + d(1));
      await send(s, 'b1_again', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          kMorning + d(2));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2, reason: 'two real payments; the third message says b1 again');
      expect(b.hero, -12000.0, reason: 'the re-send moved no money');
      expect(b.tile, 12000.0);
      expect(b.listRows, 2);
      expect(b.hdrCount, 2);
      expect(b.hdrTotal, 12000.0);
    });

    test('re-sends of two different payments fold onto their own rows', () async {
      // The shape that produced FIVE rows before this fix: three payments, then each
      // of two of them said again. Every re-send has to find its own movement, not
      // the nearest row.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + h(1));
      await send(s, 'b3', 'VM-ICICIB', bankPay('6,000.00', balance: '32,000'),
          kMorning + h(2));
      await send(s, 'b1r', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          kMorning + h(3));
      await send(s, 'b2r', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + h(4));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 3, reason: 'three real payments and two echoes of them');
      expect(b.hero, -18000.0);
      expect(b.tile, 18000.0);
      expect(b.listRows, 3);
      expect(b.hdrTotal, 18000.0);
    });

    test('a re-send between two payments still finds its own row', () async {
      // b1, then b1 said again, then b2. The repeat is nearest to b1 and must fold
      // there; a fix that searched only "any matching balance" and folded into the
      // newest would still be right here, which is why the two-payment-then-resend
      // case above exists alongside it.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'b1r', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          kMorning + h(4));
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + h(6));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2);
      expect(b.hero, -12000.0);
      expect(b.tile, 12000.0);
    });

    test('a re-send of the newest payment is not a new movement', () async {
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + h(6));
      await send(s, 'b2r', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + h(8));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2, reason: 'the coordinator\'s own shape: this already passed');
      expect(b.hero, -12000.0);
    });
  });

  // ===========================================================================
  // D4 — one predicate for the tile, the list and the header.
  // ===========================================================================
  group('D4 the drill-down totals what the tile totals', () {
    /// One ₹500 Swiggy spend and one ₹200 Swiggy refund, both inside the window.
    Future<Store> withRefund() async {
      final String dir = Directory.systemTemp.createTempSync('w12_f_').path;
      final Store s = await Store.open(path: '$dir/db.sqlite');
      addTearDown(() async {
        await s.close();
        try {
          Directory(dir).deleteSync(recursive: true);
        } catch (_) {}
      });
      final int now = DateTime.now().millisecondsSinceEpoch - h(1);
      await send(s, 's1', 'VM-HDFCBK',
          'Rs 500.00 debited from A/c XX1111 at SWIGGY. Avl Bal INR 44,500.', now);
      await send(s, 'r1', 'VM-HDFCBK',
          'Rs 200.00 credited to A/c XX1111 from SWIGGY. Avl Bal INR 44,700.',
          now + h(1));
      return s;
    }

    test('a refund is not spending: the category tile, list and header all read ₹500',
        () async {
      final Store s = await withRefund();
      final List<Map<String, Object?>> tile = await s.spendByCategory();
      final List<Map<String, Object?>> rows = await s.transactions(category: 'food');
      final ({int count, double total}) hdr = await s.filteredTotals(category: 'food');

      expect(tile, hasLength(1));
      expect(tile.single['amount'], 500.0, reason: 'the tile counts the spend only');
      expect(tile.single['count'], 1);
      expect(rows, hasLength(1), reason: 'the list behind the tile is the same set');
      expect(rows.single['amount'], 500.0);
      expect(hdr.count, 1, reason: 'the header states the tile\'s own number');
      expect(hdr.total, 500.0,
          reason: '₹700 across 2 entries was the wrong total stated authoritatively');
    });

    test('a refund is not spending: the merchant tile, list and header all read ₹500',
        () async {
      final Store s = await withRefund();
      final List<Map<String, Object?>> tile = await s.merchantSpend();
      final List<Map<String, Object?>> rows = await s.transactions(merchant: 'Swiggy');
      final ({int count, double total}) hdr =
          await s.filteredTotals(merchant: 'Swiggy');

      expect(tile.single['amount'], 500.0);
      expect(tile.single['count'], 1);
      expect(rows, hasLength(1), reason: 'the refund is not a payment to the merchant');
      expect(hdr.count, 1);
      expect(hdr.total, 500.0);
    });

    test('a debit that is not spend never reaches a category tile or its header', () async {
      // `kind` is the tile's test, not `direction`: a withdrawal is a debit and would
      // pass a direction-only filter while the tile excludes it. Rather than assume
      // which category the classifier picks for an ATM line, this asserts the
      // invariant across every category the tile reports: the header and the list
      // agree with it, row for row.
      final Store s = await fresh();
      final int now = DateTime.now().millisecondsSinceEpoch - h(1);
      await send(s, 'w1', 'VM-HDFCBK',
          'Rs 2,000.00 debited from A/c XX4321 at ATM. Avl Bal INR 42,000.', now);
      await send(s, 's1', 'VM-HDFCBK',
          'Rs 300.00 debited from A/c XX4321 at CAFE. Avl Bal INR 41,700.', now + h(1));

      final List<Map<String, Object?>> cats = await s.spendByCategory();
      expect(cats, isNotEmpty, reason: 'a ₹300 cafe debit is spend, whatever the ATM line is');
      for (final Map<String, Object?> cat in cats) {
        final String name = cat['name']! as String;
        final ({int count, double total}) hdr = await s.filteredTotals(category: name);
        final List<Map<String, Object?>> rows = await s.transactions(category: name);
        expect(hdr.count, cat['count'],
            reason: 'category "$name": the tile and the header count one set');
        expect(hdr.total, (cat['amount']! as num).toDouble(),
            reason: 'category "$name": the tile and the header total one set');
        expect(rows.length, hdr.count,
            reason: 'category "$name": below the cap, the list is the header\'s own rows');
      }
    });

    test('a refund inside the window leaves the Movements list alone', () async {
      // The Movements list is not a drill-down: it shows every parsed movement,
      // credits included, and that is what an owner scrolling it expects. Adding the
      // spend predicate to `transactions()` unconditionally would hide the refund from
      // the one screen that should show it.
      final Store s = await withRefund();
      final List<Map<String, Object?>> movements = await s.transactions();
      expect(movements, hasLength(2),
          reason: 'one spend and one refund, both parsed movements');
      expect(movements.every((Map<String, Object?> r) => r['direction'] != null), isTrue);
    });

    test('a filtered total with no category still agrees with its list', () async {
      // The aggregate and the loader must not diverge at the empty-filter case either.
      final Store s = await withRefund();
      final List<Map<String, Object?>> rows = await s.transactions(
          category: 'other');
      final ({int count, double total}) hdr =
          await s.filteredTotals(category: 'other');
      expect(hdr.count, rows.length);
    });
  });

  // ===========================================================================
  // D2 — the v11 backfill reads the movement's best evidence, not the row's own
  //      message. This is the upgrade, which has the data already in the database.
  // ===========================================================================
  group('D2 a v10 database upgraded', () {
    /// A genuine v10 database with one card payment at ₹6,000, its row created by
    /// whichever message [rowFromConfirmation] names. Both sightings are present.
    Future<String> v10Database({
      required bool rowFromConfirmation,
      int confirmAt = kMorning,
      int debitAt = kMorning + 6 * 3600000,
    }) async {
      final String dir = Directory.systemTemp.createTempSync('w12_v10_').path;
      final String path = '$dir/v10.db';
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 10,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
            await db.execute(
                'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1');
            await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
          },
        ),
      );
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'VM-ICICIB',
        'last_at': debitAt,
        'category': 'transaction',
        'created_at': kMorning,
      });
      Future<int> msg(String id, String sender, String body, int at) =>
          legacy.insert('messages', <String, Object?>{
            'external_id': id,
            'thread_id': threadId,
            'sender': sender,
            'body': body,
            'received_at': at,
            'category': 'transaction',
            'confidence': 0.9,
            'created_at': at,
          });
      final int cId = await msg('c1', 'AD-ICICIB', cardPay('6,000'), confirmAt);
      final int bId = await msg(
          'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), debitAt);
      await legacy.insert('transactions', <String, Object?>{
        'message_id': cId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'occurred_at': confirmAt,
        'cash_flow': 0,
      });
      await legacy.insert('transactions', <String, Object?>{
        'message_id': bId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'account': 'XX4321',
        'balance': 44000.0,
        'occurred_at': debitAt,
        'cash_flow': 1,
      });
      final int cardId = await legacy.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '5005',
        'label': 'ICICI 5005',
        'created_at': kMorning,
      });
      await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 6000.0,
        'paid_at': rowFromConfirmation ? confirmAt : debitAt,
        'source': 'sms',
        'dedupe_key': 'k1',
        'message_id': rowFromConfirmation ? cId : bId,
      });
      await legacy.close();
      return path;
    }

    test('a row created by the confirmation inherits the debit\'s balance and instant',
        () async {
      final Store s = await Store.open(path: await v10Database(rowFromConfirmation: true));
      addTearDown(s.close);
      final Map<String, Object?> row =
          (await s.db.query('card_payments', orderBy: 'id')).first;
      expect(row['balance'], 44000.0,
          reason: 'the ₹44,000 is in this database, on the debit\'s message');
      expect(row['balance_account'], 'XX4321');
      expect((row['cash_at']! as num).toInt(), kMorning + 6 * 3600000,
          reason: 'the cash instant is when the money left, not when the card was told');
    });

    test('the next real payment after the upgrade is counted, not folded away',
        () async {
      // R2 on round five's list: the upgrade kept exactly the defect it was written to
      // repair, because the row had no number for the next debit to be judged against.
      final Store s = await Store.open(path: await v10Database(rowFromConfirmation: true));
      addTearDown(s.close);
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + 9 * 3600000);

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2, reason: 'two real ₹6,000 payments');
      expect(b.hero, -12000.0);
      expect(b.tile, 12000.0);
    });

    test('a migrated row does not name the confirmation as owner of the cash',
        () async {
      // R5: `cash_message_id = the confirmation's message` means the money is claimed
      // by a message that reported the card's books, and the tile windows its instant.
      final Store s = await Store.open(path: await v10Database(rowFromConfirmation: true));
      addTearDown(s.close);
      final Map<String, Object?> row = (await s.db.rawQuery(
        'SELECT p.cash_message_id, m.sender FROM card_payments p '
        'LEFT JOIN messages m ON m.id = p.cash_message_id',
      )).first;
      expect(row['sender'], 'VM-ICICIB',
          reason: 'the bank owns the money; a card-side AD- sender must not');
    });

    test('the row stays out of a window it sits outside, and inside one it sits in',
        () async {
      // R4: hero and tile windowing different instants. The confirmation is before the
      // cut and the debit after it.
      final int cut = DateTime.now().millisecondsSinceEpoch - 7 * kDay;
      final Store s = await Store.open(
        path: await v10Database(
          rowFromConfirmation: true,
          confirmAt: cut - h(6),
          debitAt: cut + h(6),
        ),
      );
      addTearDown(s.close);
      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s, sinceMs: cut);
      expect(b.hero, -6000.0, reason: 'the debit is inside the window');
      expect(b.tile, 6000.0,
          reason: 'the tile must window the instant the money moved, not the confirmation');
      expect(b.listRows, 1);
    });

    test('an ordinary spend at the same amount is not adopted as evidence', () async {
      // The upgrade looks for a sighting of *this payment*, not for any transaction
      // whose amount matches. A ₹6,000 debit at a shop is a spend, not a card payment,
      // and borrowing its balance would judge the next real payment against a number
      // from the wrong movement.
      final String dir = Directory.systemTemp.createTempSync('w12_v10s_').path;
      final String path = '$dir/v10.db';
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 10,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
            await db.execute(
                'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1');
            await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
          },
        ),
      );
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'AD-ICICIB',
        'last_at': kMorning,
        'category': 'transaction',
        'created_at': kMorning,
      });
      Future<int> msg(String id, String sender, String body, int at) =>
          legacy.insert('messages', <String, Object?>{
            'external_id': id,
            'thread_id': threadId,
            'sender': sender,
            'body': body,
            'received_at': at,
            'category': 'transaction',
            'confidence': 0.9,
            'created_at': at,
          });
      final int cId = await msg('c1', 'AD-ICICIB', cardPay('6,000'), kMorning);
      // An unrelated ₹6,000 spend two hours later, which prints 70,000.
      final int shopId = await msg('shop', 'VM-HDFCBK',
          'Rs 6,000.00 debited from A/c XX1111 at CROMA. Avl Bal INR 70,000.',
          kMorning + h(2));
      await legacy.insert('transactions', <String, Object?>{
        'message_id': cId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'occurred_at': kMorning,
        'cash_flow': 0,
      });
      await legacy.insert('transactions', <String, Object?>{
        'message_id': shopId,
        'direction': 'debit',
        'kind': 'spend',
        'amount': 6000.0,
        'account': 'XX1111',
        'balance': 70000.0,
        'occurred_at': kMorning + h(2),
        'cash_flow': 1,
      });
      final int cardId = await legacy.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '5005',
        'label': 'ICICI 5005',
        'created_at': kMorning,
      });
      await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 6000.0,
        'paid_at': kMorning,
        'source': 'sms',
        'dedupe_key': 'k1',
        'message_id': cId,
      });
      await legacy.close();

      final Store s = await Store.open(path: path);
      addTearDown(s.close);
      final Map<String, Object?> row =
          (await s.db.query('card_payments', orderBy: 'id')).first;
      expect(row['balance'], isNull,
          reason: 'the shop\'s ₹70,000 belongs to a different movement');
      expect(row['balance_account'], isNull);
      expect(row['cash_message_id'], isNull,
          reason: 'no card-side message owns an account\'s money');
    });

    test('a row with no account-side sighting keeps no borrowed balance', () async {
      // The other direction: when the only sighting is the card's, there is nothing to
      // inherit. Guessing a number here would judge the next real payment against one
      // no account ever held.
      final String dir = Directory.systemTemp.createTempSync('w12_v10c_').path;
      final String path = '$dir/v10.db';
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 10,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
            await db.execute(
                'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1');
            await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
          },
        ),
      );
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'AD-ICICIB',
        'last_at': kMorning,
        'category': 'transaction',
        'created_at': kMorning,
      });
      final int cId = await legacy.insert('messages', <String, Object?>{
        'external_id': 'c1',
        'thread_id': threadId,
        'sender': 'AD-ICICIB',
        'body': cardPay('6,000'),
        'received_at': kMorning,
        'category': 'transaction',
        'confidence': 0.9,
        'created_at': kMorning,
      });
      await legacy.insert('transactions', <String, Object?>{
        'message_id': cId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'occurred_at': kMorning,
        'cash_flow': 0,
      });
      final int cardId = await legacy.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '5005',
        'label': 'ICICI 5005',
        'created_at': kMorning,
      });
      await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 6000.0,
        'paid_at': kMorning,
        'source': 'sms',
        'dedupe_key': 'k1',
        'message_id': cId,
      });
      await legacy.close();

      final Store s = await Store.open(path: path);
      addTearDown(s.close);
      final Map<String, Object?> row =
          (await s.db.query('card_payments', orderBy: 'id')).first;
      expect(row['balance'], isNull,
          reason: 'the only sighting printed no bank balance, so none may be invented');
      expect(row['cash_message_id'], isNull,
          reason: 'a card-side message never owns the account\'s money');
      expect((row['cash_at']! as num).toInt(), kMorning,
          reason: 'with no account-side instant, the row\'s own time is the only one');
    });
  });
  // ===========================================================================
  // R7 — a movement's identity is its two sides, not the distance between them.
  //
  // Round six made the balance the sole identity, which gave a sighting with no
  // balance no identity at all: it folded only if it arrived inside 24 hours of a
  // row, so a bank that debited on Friday and whose issuer confirmed on Monday left
  // a permanent orphan. The hero refused the orphan (it owns no cash) and the tile
  // and the card's `paid` counted it, so ₹6,000 left one account and a ₹20,000 bill
  // read ₹8,000 due. Two such payments read ₹18,000 paid and ₹2,000 due; three read
  // a negative due — a card claiming the bank owes the owner money.
  // ===========================================================================
  group('R7 a late confirmation is the same movement', () {
    /// One ₹6,000 debit at T and its confirmation `gap` hours later, as the four
    /// numbers the owner can see.
    Future<
        ({
          int rows,
          double hero,
          double tile,
          double paid,
          double due,
          double outstanding,
          int listRows,
        })> lateConfirmation(int gap) async {
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning + h(gap));
      final Map<String, Object?> summary = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;
      return (
        rows: (await s.db.query('card_payments')).length,
        hero: (summary['cash_net'] as num).toDouble(),
        tile: (summary['card_payments'] as num).toDouble(),
        paid: (card['paid'] as num).toDouble(),
        due: (card['due_amount'] as num).toDouble(),
        outstanding: (card['outstanding'] as num).toDouble(),
        listRows: (await s.transactionsOfKind('card_payment')).length,
      );
    }

    test('a confirmation 24, 25 or 60 hours after the debit is one payment, not two',
        () async {
      // The exact 24-hour boundary measured on e353f18, where 23 hours folded and 24
      // did not: a stopwatch deciding what happened at a bank over a weekend.
      for (final int gap in <int>[1, 6, 23, 24, 25, 36, 60]) {
        final ({
          int rows,
          double hero,
          double tile,
          double paid,
          double due,
          double outstanding,
          int listRows,
        }) b = await lateConfirmation(gap);
        expect(b.rows, 1, reason: 'gap ${gap}h: one payment, one row');
        expect(b.hero, -6000.0, reason: 'gap ${gap}h: 6000 left the account');
        expect(b.tile, 6000.0, reason: 'gap ${gap}h: the tile states the hero number');
        expect(b.listRows, 1, reason: 'gap ${gap}h: the list is the tile own rows');
        expect(b.paid, 6000.0, reason: 'gap ${gap}h: the card was paid once');
        expect(b.due, 20000.0, reason: 'gap ${gap}h: the bill is unchanged');
        expect(b.outstanding, 14000.0,
            reason: 'gap ${gap}h: a 20000 bill less 6000 actually paid');
      }
    });

    test('a confirmation that arrives after the month turns over still folds', () async {
      // The decisive case for evidence over a clock: a debit on the 30th and the
      // issuer confirmation on the 2nd are 72 hours and one calendar month apart, and
      // are still one payment. Any window narrow enough to be safe reopens the phantom
      // on exactly this shape.
      final Store s = await fresh();
      final int dec30 = DateTime.utc(2026, 12, 30, 14).millisecondsSinceEpoch;
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), dec30);
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), dec30 + h(72));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 1, reason: 'one movement, however far apart the two sides print');
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0);
      expect(b.listRows, 1);
    });

    test('two real payments confirmed 60 hours late are two, not three', () async {
      // A2 exactly as measured: on e353f18 this read rows=3, tile=18000 and the card
      // ₹2,000 due when ₹12,000 had been paid.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning + h(60));
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'), kMorning + d(10));
      await send(s, 'c2', 'AD-ICICIB', cardPay('6,000'), kMorning + d(10) + h(60));

      final Map<String, Object?> summary = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((await s.db.query('card_payments')).length, 2, reason: 'two real payments');
      expect((summary['cash_net'] as num).toDouble(), -12000.0);
      expect((summary['card_payments'] as num).toDouble(), 12000.0);
      expect((card['paid'] as num).toDouble(), 12000.0);
      expect((card['outstanding'] as num).toDouble(), 8000.0,
          reason: 'a 20000 bill less 12000 paid');
    });

    test('three real payments each confirmed 60 hours late are three, not six',
        () async {
      // A3: where e353f18 read outstanding −16,000, a card tile claiming the bank owed
      // the owner money.
      final Store s = await fresh();
      for (final (String id, int day, String bal) in <(String, int, String)>[
        ('b1', 0, '44,000'),
        ('b2', 10, '38,000'),
        ('b3', 20, '32,000'),
      ]) {
        await send(s, 'bank_$id', 'VM-ICICIB',
            bankPay('6,000.00', balance: bal), kMorning + d(day));
        await send(s, 'card_$id', 'AD-ICICIB', cardPay('6,000'),
            kMorning + d(day) + h(60));
      }

      final Map<String, Object?> summary = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((await s.db.query('card_payments')).length, 3);
      expect((summary['cash_net'] as num).toDouble(), -18000.0);
      expect((summary['card_payments'] as num).toDouble(), 18000.0);
      expect((card['paid'] as num).toDouble(), 18000.0);
      expect((card['outstanding'] as num).toDouble(), 2000.0,
          reason: 'a 20000 bill less 18000 paid, never a negative due');
    });

    test('a lone confirmation with no debit anywhere still settles the bill', () async {
      // The control that stops the invariant from swallowing real payments: the issuer
      // confirmation may be the only sighting the owner ever gets, and
      // `card_outstanding_test.dart` pins that it pays the bill down.
      final Store s = await fresh();
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning);

      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((card['paid'] as num).toDouble(), 6000.0);
      expect((card['outstanding'] as num).toDouble(), 14000.0);
      expect(((await s.ledgerSummary())['card_payments'] as num).toDouble(), 6000.0,
          reason: 'the tile counts it: no account moved, but nothing marks it a phantom');
    });

    test('a credit of the payment size between the two sides separates them', () async {
      // The evidence rule must not fold a confirmation onto a debit a refund of the
      // same size already answered: 6000 out, 6000 back, then a second 6000 out is two
      // movements even though the confirmation printed no balance.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'refund', 'VM-ICICIB',
          'Rs 6,000.00 credited to your account as a merchant refund. Avl Bal INR 50,000.',
          kMorning + h(2));
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning + h(4));
      await send(s, 'c2', 'AD-ICICIB', cardPay('6,000'), kMorning + h(64));

      final Map<String, Object?> summary = await s.ledgerSummary();
      expect((await s.db.query('card_payments')).length, 2,
          reason: '6000 came back and went out again: two movements');
      expect((summary['card_payments'] as num).toDouble(), 12000.0);
    });
  });

  // ===========================================================================
  // R7 — a row that owns no cash may not be counted, whatever the fold did. This is
  // the invariant that keeps a future fold mistake off the card's due.
  // ===========================================================================
  group('R7 a row that owns no cash cannot reach a total', () {
    test('a cash-less duplicate cannot reach the tile, the list or the paid total',
        () async {
      // Pinned by inserting the row the fold must never write: same amount, same card,
      // same statement, no cash owner. This is what e353f18 wrote for a confirmation
      // 25 hours late, and counting it is how the card due came out ₹6,000 low.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      final Map<String, Object?> real =
          (await s.db.query('card_payments', orderBy: 'id')).single;
      await s.db.insert('card_payments', <String, Object?>{
        'card_id': real['card_id'],
        'cycle_key': real['cycle_key'],
        'amount': 6000.0,
        'paid_at': kMorning + h(30),
        'source': real['source'],
        'dedupe_key': 'orphan',
        'message_id': real['message_id'],
        'balance': null,
        'balance_account': null,
        'cash_at': kMorning + h(30),
        'cash_message_id': null,
      });

      final Map<String, Object?> summary = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;
      final List<Map<String, Object?>> list = await s.transactionsOfKind('card_payment');
      final ({int count, double total}) hdr = await s.movementTotals('card_payment');

      expect((summary['card_payments'] as num).toDouble(), 6000.0,
          reason: 'the tile counts cash, and that row owns none');
      expect((summary['cash_net'] as num).toDouble(), -6000.0);
      expect((card['paid'] as num).toDouble(), 6000.0,
          reason: 'the card due is what the owner pays; it may not count a phantom');
      expect((card['outstanding'] as num).toDouble(), 14000.0);
      expect(list, hasLength(1), reason: 'the list behind the tile is the tile');
      expect(list.single['amount'], 6000.0);
      expect(hdr.count, 1, reason: 'and the header above the list agrees with both');
      expect(hdr.total, 6000.0);
    });

    test('two confirmations at one amount with no debit are two sightings, not one',
        () async {
      // The other side of the invariant: with nothing owning the cash, neither row is a
      // duplicate of the other, so both pay the bill. Losing a real payment is the
      // worse error of the two, and this is the shape that would lose one.
      final Store s = await fresh();
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning);
      await send(s, 'c2', 'AD-ICICIB', cardPay('6,000'), kMorning + d(3));

      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((await s.db.query('card_payments')).length, 2);
      expect((card['paid'] as num).toDouble(), 12000.0,
          reason: 'two confirmations, nothing to tell them apart, both count');
      expect((card['outstanding'] as num).toDouble(), 8000.0);
    });

    test('a confirmation is not folded into a payment filed under another statement',
        () async {
      // A confirmation and its debit are one movement because they pay the same
      // statement, not merely because they are the same amount on the same card. A
      // ₹6,000 payment made against November's bill and a ₹6,000 confirmation for
      // December's are two movements, and folding them together would settle December's
      // bill with November's money.
      final String dir = Directory.systemTemp.createTempSync('w12_stmt_').path;
      final Store s = await Store.open(path: '$dir/db.sqlite');
      addTearDown(() async {
        await s.close();
        try {
          Directory(dir).deleteSync(recursive: true);
        } catch (_) {}
      });
      // November's statement, ₹9,000 due on 5 November.
      await send(s, 'nov_bill', 'AD-ICICIB',
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.9,000. '
          'Due date 05-11-2026.', DateTime.utc(2026, 10, 20).millisecondsSinceEpoch);
      // Paid ₹6,000 against it on 2 November.
      await send(s, 'nov_pay', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          DateTime.utc(2026, 11, 2, 10).millisecondsSinceEpoch);
      // December's statement, and a ₹6,000 confirmation for it.
      await send(s, 'dec_bill', 'AD-ICICIB',
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
          'Due date 05-12-2026.', DateTime.utc(2026, 11, 20).millisecondsSinceEpoch);
      await send(s, 'dec_confirm', 'AD-ICICIB', cardPay('6,000'),
          DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch);

      final List<Map<String, Object?>> rows = await s.db.query('card_payments', orderBy: 'id');
      // `cardCycles()` reports the newest bill per card, so December is the one in view.
      final Map<String, Object?> dec = (await s.cardCycles()).single;
      expect(rows, hasLength(2),
          reason: 'November\'s payment and December\'s confirmation are two movements');
      expect(rows.map((Map<String, Object?> r) => '${r['cycle_key']}').toSet(),
          <String>{'2026-11', '2026-12'},
          reason: 'each movement is filed under the statement it pays');
      expect('${dec['cycle_key']}', '2026-12');
      expect((dec['paid'] as num).toDouble(), 6000.0,
          reason: 'December is settled by its own ₹6,000, not November\'s payment');
    });
  });

  // ===========================================================================
  // R7 Defect B — the upgrade made the same 24-hour assumption, so a genuine 1.6.x
  // row whose debit landed a weekend later came out with no balance and swallowed
  // the next real payment.
  // ===========================================================================
  group('R7 the upgrade behind a weekend', () {
    /// A genuine v10 database whose row was created by the confirmation and whose only
    /// account-side sighting is [debitAt], three days later. QA built this shape by
    /// hand (M4) precisely so the test cannot agree with the code by sharing a helper.
    Future<String> v10Weekend() async {
      final String dir = Directory.systemTemp.createTempSync('w12_v10w_').path;
      final String path = '$dir/v10.db';
      final Database legacy = await databaseFactory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 10,
          onCreate: (Database db, int version) async {
            await Store.createV6Schema(db);
            await db.execute(
                'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1');
            await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
          },
        ),
      );
      final int debitAt = kMorning + d(3);
      final int threadId = await legacy.insert('threads', <String, Object?>{
        'address': 'VM-ICICIB',
        'last_at': debitAt,
        'category': 'transaction',
        'created_at': kMorning,
      });
      Future<int> msg(String id, String sender, String body, int at) =>
          legacy.insert('messages', <String, Object?>{
            'external_id': id,
            'thread_id': threadId,
            'sender': sender,
            'body': body,
            'received_at': at,
            'category': 'transaction',
            'confidence': 0.9,
            'created_at': at,
          });
      final int cId = await msg('c1', 'AD-ICICIB', cardPay('6,000'), kMorning);
      final int bId = await msg(
          'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), debitAt);
      await legacy.insert('transactions', <String, Object?>{
        'message_id': cId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'occurred_at': kMorning,
        'cash_flow': 0,
      });
      await legacy.insert('transactions', <String, Object?>{
        'message_id': bId,
        'direction': 'debit',
        'kind': 'card_payment',
        'amount': 6000.0,
        'account': 'XX4321',
        'balance': 44000.0,
        'occurred_at': debitAt,
        'cash_flow': 1,
      });
      final int cardId = await legacy.insert('cards', <String, Object?>{
        'issuer': 'icici',
        'last4': '5005',
        'label': 'ICICI 5005',
        'created_at': kMorning,
      });
      await legacy.insert('card_payments', <String, Object?>{
        'card_id': cardId,
        'cycle_key': '2026-12',
        'amount': 6000.0,
        'paid_at': kMorning,
        'source': 'sms',
        'dedupe_key': 'k1',
        'message_id': cId,
      });
      await legacy.close();
      return path;
    }

    test('a v10 row whose only sighting is three days away keeps its balance',
        () async {
      // M4. The 3-day gap is ordinary: a debit the bank posted on Monday for a payment
      // the card confirmed on Friday. On e353f18 this upgraded with balance NULL.
      final Store s = await Store.open(path: await v10Weekend());
      addTearDown(s.close);
      final Map<String, Object?> row =
          (await s.db.query('card_payments', orderBy: 'id')).first;
      expect(row['balance'], 44000.0, reason: 'the debit printed it; the row keeps it');
      expect(row['balance_account'], 'XX4321');
      expect((row['cash_at']! as num).toInt(), kMorning + d(3),
          reason: 'the cash instant is when the money left');
      expect(row['cash_message_id'], isNotNull,
          reason: 'the bank message owns the money, however late it printed');
    });

    test('the next real payment after that upgrade is counted, not folded away',
        () async {
      // M7: on e353f18 this read rows=1, hero=−12,000, tile=6,000 — ₹12,000 left two
      // accounts and the screen said one ₹6,000 payment.
      final Store s = await Store.open(path: await v10Weekend());
      addTearDown(s.close);
      await send(s, 'b2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'),
          kMorning + d(20));

      final ({int rows, double hero, double tile, int listRows, double listSum,
          int hdrCount, double hdrTotal}) b = await books(s);
      expect(b.rows, 2, reason: 'two real 6000 payments');
      expect(b.hero, -12000.0);
      expect(b.tile, 12000.0);
      expect(b.listRows, 2);
      expect(b.listSum, 12000.0);
    });
  });

  // ===========================================================================
  // R7 the screen — one payment is one row on the Movements list too.
  //
  // The list was fed by `transactions()`, which has a row per *message*, so a payment
  // seen from both sides drew twice: "2 parsed", two −₹6,000 rows, above a hero of
  // −₹6,000 and a card of ₹14,000 due. The tile, the drill-down and the card all read
  // `card_payments`; the list did not. The list now reads that table for card payments,
  // and these tests hold the two queries to the same answer so they cannot diverge
  // again.
  // ===========================================================================
  group('R7 the Movements list states the tile total', () {
    /// What the list draws, what the drill-down draws, and the caption above both.
    Future<
        ({
          int listRows,
          double listSum,
          int drillRows,
          double drillSum,
          int caption,
          double hero,
          double tile,
        })> onScreen(Store s, {int? sinceMs}) async {
      final List<Map<String, Object?>> list = await s.transactions(sinceMs: sinceMs);
      final List<Map<String, Object?>> drill =
          await s.transactionsOfKind('card_payment', sinceMs: sinceMs);
      double sum(List<Map<String, Object?>> rows) => rows.fold<double>(
          0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble());
      final Map<String, Object?> summary = await s.ledgerSummary(sinceMs: sinceMs);
      return (
        listRows: list.length,
        listSum: sum(list),
        drillRows: drill.length,
        drillSum: sum(drill),
        caption: (summary['count'] as num).toInt(),
        hero: (summary['cash_net'] as num).toDouble(),
        tile: (summary['card_payments'] as num).toDouble(),
      );
    }

    test('one payment confirmed 25 or 60 hours late draws one row', () async {
      for (final int gap in <int>[6, 24, 25, 60]) {
        final Store s = await fresh();
        await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
        await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning + h(gap));

        final b = await onScreen(s);
        expect(b.listRows, 1, reason: 'gap ${gap}h: the list draws one movement');
        expect(b.listSum, 6000.0, reason: 'gap ${gap}h: and totals 6,000, not 12,000');
        expect(b.drillRows, b.listRows,
            reason: 'gap ${gap}h: the drill-down and the list are one question');
        expect(b.drillSum, b.listSum, reason: 'gap ${gap}h: and the same answer');
        expect(b.caption, b.listRows,
            reason: 'gap ${gap}h: the caption counts the rows it captions');
        expect(b.hero, -6000.0, reason: 'gap ${gap}h: one debit left the bank');
        expect(b.tile, 6000.0, reason: 'gap ${gap}h: one movement was paid to the card');
      }
    });

    test('two and three late-confirmed payments draw two and three rows', () async {
      final Store two = await fresh();
      for (final (String id, int day, String bal) in <(String, int, String)>[
        ('b1', 0, '44,000'),
        ('b2', 10, '38,000'),
      ]) {
        await send(two, 'bank_$id', 'VM-ICICIB',
            bankPay('6,000.00', balance: bal), kMorning + d(day));
        await send(two, 'card_$id', 'AD-ICICIB', cardPay('6,000'),
            kMorning + d(day) + h(60));
      }
      final b2 = await onScreen(two);
      expect(b2.listRows, 2);
      expect(b2.listSum, 12000.0);
      expect(b2.drillRows, 2);
      expect(b2.drillSum, 12000.0);
      expect(b2.caption, 2);
      expect(b2.hero, -12000.0);
      expect(b2.tile, 12000.0);

      final Store three = await fresh();
      for (final (String id, int day, String bal) in <(String, int, String)>[
        ('b1', 0, '44,000'),
        ('b2', 10, '38,000'),
        ('b3', 20, '32,000'),
      ]) {
        await send(three, 'bank_$id', 'VM-ICICIB',
            bankPay('6,000.00', balance: bal), kMorning + d(day));
        await send(three, 'card_$id', 'AD-ICICIB', cardPay('6,000'),
            kMorning + d(day) + h(60));
      }
      final b3 = await onScreen(three);
      expect(b3.listRows, 3);
      expect(b3.listSum, 18000.0);
      expect(b3.drillRows, 3);
      expect(b3.drillSum, 18000.0);
      expect(b3.caption, 3);
      expect(b3.hero, -18000.0);
      expect(b3.tile, 18000.0);
    });

    test('a spend beside the payment is still drawn, and the caption counts both',
        () async {
      // The list is not only card payments. A coffee must keep its row, and the caption
      // must count the coffee and the payment without counting the confirmation echo.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning + h(60));
      await send(s, 'coffee', 'VM-ICICIB',
          'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 43,500.', kMorning + h(2));

      final b = await onScreen(s);
      expect(b.listRows, 2, reason: 'the payment and the coffee');
      expect(b.listSum, 6500.0, reason: '6,000 paid + 500 spent, and the echo not counted');
      expect(b.caption, 2, reason: 'the caption counts exactly the rows it captions');
      expect(b.drillRows, 1, reason: 'the card drill-down is payments only');
      expect(b.drillSum, 6000.0);
      expect(b.hero, -6500.0);
      expect(b.tile, 6000.0);

      final List<Map<String, Object?>> rows = await s.transactions();
      expect(
        rows.where((Map<String, Object?> r) => r['kind'] == 'card_payment'),
        hasLength(1),
        reason: 'one card movement, not the debit and its confirmation',
      );
      expect(rows.any((Map<String, Object?> r) => r['kind'] == 'spend'), isTrue,
          reason: 'the coffee keeps its row');
    });

    test('the confirmation\'s message still opens, and the inbox still has it',
        () async {
      // Hiding the echo is a read-time decision about the *movement* list. The message
      // must stay in the inbox, and the row that is drawn must open its own SMS.
      final Store s = await fresh();
      await send(s, 'b1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
      await send(s, 'c1', 'AD-ICICIB', cardPay('6,000'), kMorning + h(60));

      final List<Map<String, Object?>> inbox = await s.messages(limit: 50, offset: 0);
      expect(
        inbox.any((Map<String, Object?> m) => '${m['body']}'.contains('Payment of Rs 6,000')),
        isTrue,
        reason: 'the issuer\'s confirmation is still a message in the inbox',
      );

      final List<Map<String, Object?>> rows = await s.transactions();
      final Map<String, Object?> payment = rows.firstWhere(
          (Map<String, Object?> r) => r['kind'] == 'card_payment');
      expect(payment['message_id_ref'], isNotNull,
          reason: 'a drawn movement can open the SMS it came from');
      expect(payment['body'], isNotNull);
      expect(payment['sender'], isNotNull);
    });
  });

  // ===========================================================================
  // R7 R12 — "debit-first loses the payment at a window boundary". Measured, it is
  // not an arrival-order defect: with the debit at the same instant both orders give
  // identical books, and the only case that reads zero is the one where the debit
  // itself is outside the window — which is the window doing its job, not losing a
  // payment. Pinned both ways so neither claim can drift.
  // ===========================================================================
  group('R7 the window boundary', () {
    /// The same two messages, the same instants, either arrival order.
    Future<({double hero, double tile, int listRows, double listSum})> run({
      required int cut,
      required int debitAt,
      required int confirmAt,
      required bool confirmFirst,
    }) async {
      final Store s = await fresh();
      if (confirmFirst) {
        await send(s, 'c', 'AD-ICICIB', cardPay('6,000'), confirmAt);
        await send(s, 'd', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), debitAt);
      } else {
        await send(s, 'd', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), debitAt);
        await send(s, 'c', 'AD-ICICIB', cardPay('6,000'), confirmAt);
      }
      final Map<String, Object?> summary = await s.ledgerSummary(sinceMs: cut);
      final List<Map<String, Object?>> list =
          await s.transactionsOfKind('card_payment', sinceMs: cut);
      return (
        hero: (summary['cash_net'] as num).toDouble(),
        tile: (summary['card_payments'] as num).toDouble(),
        listRows: list.length,
        listSum: list.fold<double>(
            0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble()),
      );
    }

    test('the same two messages give the same books in either order', () async {
      // The debit inside the window in both cases; only which SMS arrived first differs.
      final int cut = DateTime.now().millisecondsSinceEpoch - 7 * kDay;
      final int debitAt = cut + h(6);
      final int confirmAt = cut + h(12);

      final ({double hero, double tile, int listRows, double listSum}) confirmFirst =
          await run(cut: cut, debitAt: debitAt, confirmAt: confirmAt, confirmFirst: true);
      final ({double hero, double tile, int listRows, double listSum}) debitFirst =
          await run(cut: cut, debitAt: debitAt, confirmAt: confirmAt, confirmFirst: false);

      for (final (String order, ({double hero, double tile, int listRows, double listSum}) b)
          in <(String, ({double hero, double tile, int listRows, double listSum}))>[
        ('confirmation first', confirmFirst),
        ('debit first', debitFirst),
      ]) {
        expect(b.hero, -6000.0, reason: '$order: one account moved, inside the window');
        expect(b.tile, 6000.0, reason: '$order: the tile states the hero number');
        expect(b.listRows, 1, reason: '$order: one payment behind the total');
        expect(b.listSum, 6000.0, reason: '$order: and it totals the tile');
      }
    });

    test('a movement whose debit is outside the window is out of both totals', () async {
      // QA R12's "debit-first" half: the debit was dated before the cut in one order and
      // after it in the other, so the two runs were two scenarios, not two orders. A
      // payment that left the account before the window is outside it however its SMS
      // are ordered — and the hero and the tile agree about that, which is the thing
      // the round-six release note claimed.
      final int cut = DateTime.now().millisecondsSinceEpoch - 7 * kDay;
      for (final bool confirmFirst in <bool>[true, false]) {
        final ({double hero, double tile, int listRows, double listSum}) b = await run(
          cut: cut,
          debitAt: cut - h(6),
          confirmAt: cut + h(6),
          confirmFirst: confirmFirst,
        );
        final String order = confirmFirst ? 'confirmation first' : 'debit first';
        expect(b.hero, 0.0, reason: '$order: the debit is outside the window');
        expect(b.tile, b.hero, reason: '$order: the two screens agree, at zero');
      }
    });
  });
}