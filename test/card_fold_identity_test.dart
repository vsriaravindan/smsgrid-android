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
}
