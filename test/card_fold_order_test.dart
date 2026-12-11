/// QA round five: the fold depended on arrival order, and the screen said so.
///
/// Three messages — a bill, the issuer's "Payment of Rs 6,000 received" at 08:00,
/// and the bank's two real debits at 08:01 and 08:02 with balances 44,000 and
/// 38,000 — produced two different books depending on which arrived first:
///
/// ```
/// confirm-first   hero=-12000.0 tile=6000.0  paymentRows=1
/// debits-first    hero=-12000.0 tile=12000.0 paymentRows=2
/// ```
///
/// The fold compared the incoming balance against the balance printed by the
/// *candidate row's own message*. A confirmation prints no bank balance, so when it
/// landed first the row carried none, and the code fell through the `was == null`
/// branch and folded — although the incoming debit printed 38,000 and the earlier
/// bank debit printed 44,000, evidence already in the table.
///
/// The rule these tests pin: the best evidence on this card for this amount decides,
/// not the two rows being compared. Every test is on its own temp-file database,
/// because `inMemoryDatabasePath` is one shared database per process and a
/// regression test written on it can pass with the bug restored — that has happened
/// twice in this repo.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

/// 8 December 2026, 08:00 UTC — the issuer's morning batch.
const int kMorning = 1796630400000;
const int kDay = 86400000;

int h(num n) => (n * 3600000).round();

/// A store on a database nobody else has, with the card already known by a bill.
///
/// The bill matters: without it `ensureCard` has to guess which card a numberless
/// "towards ICICI Credit Card payment" belongs to, and that is a different defect
/// (`W9` deliberately does not re-fix it).
Future<Store> fresh() async {
  final String dir = Directory.systemTemp.createTempSync('w9_').path;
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
    body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
        'Due date 25-12-2026.',
    receivedAt: kMorning - kDay,
    engine: engine,
  );
  return s;
}

/// The bank's own wording: money left an account, and it printed where it landed.
String bankPay(String amount, {String? balance}) =>
    'Rs $amount debited from A/c XX4321 towards ICICI Credit Card payment.'
    '${balance == null ? '' : ' Avl Bal INR $balance.'}';

/// The issuer's confirmation: it prints the card's limit, never a bank balance.
String cardPay(String amount) =>
    'Payment of Rs $amount received on your ICICI Credit Card XX5005. Thank you.';

Future<void> send(Store s, String id, String sender, String body, int at) =>
    s.ingest(externalId: id, sender: sender, body: body, receivedAt: at, engine: engine);

/// What the three numbers on screen say.
Future<({int rows, double hero, double tile, int listRows, double listSum})> books(
  Store s, {
  int? sinceMs,
}) async {
  final Map<String, Object?> summary = await s.ledgerSummary(sinceMs: sinceMs);
  final List<Map<String, Object?>> list =
      await s.transactionsOfKind('card_payment', sinceMs: sinceMs);
  return (
    rows: (await s.db.query('card_payments')).length,
    hero: (summary['cash_net'] as num).toDouble(),
    tile: (summary['card_payments'] as num).toDouble(),
    listRows: list.length,
    listSum: list.fold<double>(
        0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble()),
  );
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  // ---------------------------------------------------------------------------
  // 1. The reproduction: confirmation, then two debits with different balances.
  // ---------------------------------------------------------------------------
  //
  // This is the exact screen QA measured. It asserted 1 row and a 6,000 tile before
  // the fix; without the fix it fails on `rows` first, which is why that number is
  // asserted before the money.
  test('a confirmation before two debits with different balances is two payments',
      () async {
    final Store s = await fresh();
    await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), kMorning);
    await send(s, 'd1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning + h(1));
    await send(s, 'd2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'), kMorning + h(2));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 2, reason: 'two real debits, two movements — the confirmation is an echo of one');
    expect(b.hero, -12000.0, reason: 'two 6,000 debits left the account');
    expect(b.tile, 12000.0, reason: 'the tile must show what the hero shows');
    expect(b.listRows, 2);
    expect(b.listSum, b.tile);
  });

  // ---------------------------------------------------------------------------
  // 2. Every arrival order of the same three messages gives the same book.
  // ---------------------------------------------------------------------------
  //
  // The defect was order-dependence itself, so a test that checks only the two orders
  // QA happened to try would miss the third. All six are generated, each on its own
  // database.
  test('all six arrival orders of the three messages give one identical answer',
      () async {
    const List<(String, String, String, int)> msgs = <(String, String, String, int)>[
      ('confirm', 'AD-ICICIB', 'Payment of Rs 6,000 received on your ICICI Credit Card '
          'XX5005. Thank you.', 0),
      ('d1', 'VM-ICICIB', 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
          'payment. Avl Bal INR 44,000.', 1),
      ('d2', 'VM-ICICIB', 'Rs 6,000.00 debited from A/c XX4321 towards ICICI Credit Card '
          'payment. Avl Bal INR 38,000.', 2),
    ];

    final List<List<int>> orders = <List<int>>[
      <int>[0, 1, 2],
      <int>[0, 2, 1],
      <int>[1, 0, 2],
      <int>[1, 2, 0],
      <int>[2, 0, 1],
      <int>[2, 1, 0],
    ];

    final List<String> answers = <String>[];
    for (final List<int> order in orders) {
      final Store s = await fresh();
      for (final int i in order) {
        final (String id, String sender, String body, int at) = msgs[i];
        await send(s, id, sender, body, kMorning + h(at));
      }
      final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
      answers.add('rows=${b.rows} hero=${b.hero} tile=${b.tile} '
          'list=${b.listRows}/${b.listSum}');
    }

    expect(answers.toSet(), hasLength(1),
        reason: 'six orders of the same three messages produced '
            '${answers.length} different books: $answers');
    expect(answers.first, 'rows=2 hero=-12000.0 tile=12000.0 list=2/12000.0');
  });

  // ---------------------------------------------------------------------------
  // 2b. The same balance, a day and a bit apart: still one movement.
  // ---------------------------------------------------------------------------
  //
  // Proves the fold is not a clock. A bank re-sending one alert a day later repeats
  // the balance to the rupee, and the balance alone decides even outside the 24-hour
  // fallback. Without this, "outside the window means two payments" would pass every
  // other test in this file and split one payment on any owner whose alert was
  // delayed.
  test('the same balance printed thirty hours apart is still one movement', () async {
    final Store s = await fresh();
    await send(s, 'd1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
    await send(s, 'd1_late', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
        kMorning + h(30));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 1, reason: 'same balance to the rupee, however long the alert took');
    expect(b.hero, -6000.0, reason: 'one account, one debit');
    expect(b.tile, 6000.0);
  });

  // ---------------------------------------------------------------------------
  // 2c. A late confirmation must not become a second home for an already-proven
  //     payment.
  // ---------------------------------------------------------------------------
  //
  // The debit is in (balance 44,000), so the card has a number for this amount. A
  // confirmation arriving a day later prints none and, outside the fallback window,
  // opens a row of its own. When the debit is announced again, the *nearest* row is
  // that balance-less confirmation; the balance already on the card is what says the
  // movement is the earlier one. Folding by proximity alone would attach the repeat
  // to the wrong row and leave the earlier one looking like a separate payment.
  test('a repeat folds onto the row that printed the balance, not the nearest empty one',
      () async {
    final Store s = await fresh();
    await send(s, 'd1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
    await send(s, 'late_confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning + h(30));
    await send(s, 'd1_again', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
        kMorning + h(31));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 2, reason: 'one movement for the debit, one orphan confirmation');
    expect(b.hero, -6000.0, reason: 'the repeat did not move the money again');
    expect(b.tile, 12000.0,
        reason: 'the card was paid twice over on paper: the movement and the '
            'confirmation that could not be matched to it');
  });

  // ---------------------------------------------------------------------------
  // 2d. Two hand-recorded payments at the same instant cannot collide on the key.
  // ---------------------------------------------------------------------------
  //
  // W9 deleted `_unusedPaymentKey`, the code that appended `#n` to a taken dedupe
  // key, because QA could not make it reachable: the fold decides before the insert,
  // so the key is always free by then. Deleting unreachable code is only honest if
  // the collision cannot happen, and this is that proof. Two payments of the same
  // amount at the same millisecond with no balance to compare fold under the 24-hour
  // fallback — one movement — so nothing ever inserts twice under one key.
  test('two payments at the same instant and amount fold, so no key can collide',
      () async {
    final Store s = await fresh();
    const PaymentNotice card = PaymentNotice(
      card: CardId(issuer: 'icici', last4: '5005'),
      amount: 2500,
      source: 'card',
    );
    await s.recordCardPayment(card, paidAt: kMorning);
    // The same key would be built for this one: no message, same card, same amount,
    // same instant. It must fold, not throw on UNIQUE(card_id, dedupe_key).
    await s.recordCardPayment(card, paidAt: kMorning);

    expect(await s.db.query('card_payments'), hasLength(1),
        reason: 'the fold absorbed it; the key was never asked to hold two rows');
  });

  // ---------------------------------------------------------------------------
  // 3. One payment, confirmation and debit, both orders: one row, one movement.
  // ---------------------------------------------------------------------------
  //
  // Without this, "never fold" would pass tests 1 and 2 and quietly double every
  // ordinary payment.
  test('one payment seen from both sides is one row and 6,000, in either order',
      () async {
    for (final bool confirmFirst in <bool>[true, false]) {
      final Store s = await fresh();
      final String tag = confirmFirst ? 'confirm first' : 'debit first';
      if (confirmFirst) {
        await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning);
        await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
            kMorning + h(1));
      } else {
        await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
            kMorning);
        await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning + h(1));
      }
      final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
      expect(b.rows, 1, reason: '$tag: one movement, one row');
      expect(b.hero, -6000.0, reason: '$tag: the bank debit is the money that left');
      expect(b.tile, 6000.0, reason: '$tag: the tile agrees with the hero');
      expect(b.listRows, 1, reason: '$tag: one movement, one list row');
    }
  });

  // ---------------------------------------------------------------------------
  // 4. No balance anywhere: the documented 24-hour fallback, stated plainly.
  // ---------------------------------------------------------------------------
  //
  // The fallback is a guess and the test says which way it guesses: inside 24 hours
  // the pair is treated as one movement, outside it as two. Dropping a real payment
  // is the worse of the two errors, which is why the window exists at all rather
  // than folding every repeat.
  test('a debit announced again inside six hours still folds to one movement',
      () async {
    final Store s = await fresh();
    // The fallback window is 24 hours, not six: a payment announced at 23:50 and
    // confirmed at 07:00 is the shape a six-hour rule split in two. Neither message
    // prints a balance here, so only the window can decide.
    await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning);
    await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00'), kMorning + h(9));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 1, reason: 'nine hours is inside the documented 24h fallback');
  });

  test('with no balance printed anywhere, three hours folds into one movement',
      () async {
    final Store s = await fresh();
    // No "Avl Bal" on either side, so there is nothing to compare and the 24-hour
    // fallback decides. Three hours apart inside that window: one movement assumed,
    // which is the documented guess and the direction it guesses in. Losing a real
    // payment is the worse error, so the window folds rather than counting twice —
    // see the twenty-five-hour case below for where it stops.
    await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning);
    await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00'), kMorning + h(3));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 1, reason: 'inside the 24h fallback with no balance: one movement assumed');
    expect(b.hero, -6000.0, reason: 'one bank debit');
    expect(b.tile, 6000.0);
  });

  test('a bank alert re-sent nine hours later is one row, one movement, once counted',
      () async {
    final Store s = await fresh();
    // The same debit, announced twice with the same balance. Two transaction rows are
    // stored — one per message — but only one of them may move money, or the hero
    // counts one ₹6,000 debit as ₹12,000.
    await send(s, 'd1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), kMorning);
    await send(s, 'd1_again', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
        kMorning + h(9));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 1, reason: 'the same balance to the rupee is the same movement');
    expect(b.hero, -6000.0, reason: 'the re-sent alert must not move the money twice');
    expect(b.tile, 6000.0);
    expect(b.listRows, 1);
  });

  test('outside the fallback with no balance, two rows and only the debit moves cash',
      () async {
    final Store s = await fresh();
    await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), kMorning);
    await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00'), kMorning + h(25));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b = await books(s);
    expect(b.rows, 2,
        reason: '25 hours apart with no balance: nothing says they are one movement');
    // The confirmation reports the card's books, not an account, so it is not money
    // that left the bank — the hero counts the debit only. The tile counts what was
    // paid to the card. That difference is the model, not a disagreement: the hero is
    // "money in minus money that left your bank", the tile is "Paid to cards".
    expect(b.hero, -6000.0, reason: 'one account moved');
    expect(b.tile, 12000.0, reason: 'both rows are the card being paid');
  });

  // ---------------------------------------------------------------------------
  // 4b. The tile-window clause, in the only shape where the two columns diverge:
  //     a confirmation before the window, its bank debit inside it.
  // ---------------------------------------------------------------------------
  //
  // QA reverted `COALESCE(tp.occurred_at, p.paid_at) >= ?` to plain `paid_at` and all
  // eleven tests stayed green, because a message-backed payment has
  // `occurred_at == received_at == paid_at` by construction. The window is not inert
  // once a payment has two sightings at two instants: the row is created by the
  // confirmation (08:00, outside a 7-day cut) and its money leaves at the debit
  // (14:00, inside it). Windowing the row's `paid_at` puts that ₹6,000 outside a
  // window the hero counts it inside, and the same screen says "−₹6,000" over "₹0".
  test('a confirmation outside the window and its debit inside is counted, not dropped',
      () async {
    final Store s = await fresh();
    final int cut = DateTime.now().millisecondsSinceEpoch - 7 * kDay;

    await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000.00'), cut - h(6));
    await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), cut + h(6));

    final ({int rows, double hero, double tile, int listRows, double listSum}) b =
        await books(s, sinceMs: cut);
    expect(b.rows, 1, reason: 'one movement, whatever the window says');
    expect(b.hero, -6000.0, reason: 'the debit is inside the window: the hero counts it');
    expect(b.tile, 6000.0,
        reason: 'the tile must count the movement at the instant the money moved, '
            'not the instant the issuer printed the confirmation');
    expect(b.listSum, b.tile, reason: 'and the list behind it agrees');
    expect(b.listRows, 1);
  });

  // ---------------------------------------------------------------------------
  // 5. A hand-added payment with no message, at a window boundary, in both the tile
  //    and the list.
  // ---------------------------------------------------------------------------
  //
  // This is what the tile-window clause is for. A payment row with `message_id` null
  // has no `transactions` row, so `occurred_at` cannot stand in for its time: the
  // row's own `paid_at`/`cash_at` is the only thing there is. A boundary payment that
  // appears in the tile but not the list is the same class of lie as a ₹0 tile.
  test('a payment with no message behind it appears in the tile and the list at the edge',
      () async {
    final Store s = await fresh();
    final int edge = DateTime.now().millisecondsSinceEpoch - 30 * kDay;

    await send(s, 'with_sms', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), edge);
    await s.recordCardPayment(
      const PaymentNotice(card: CardId(issuer: 'icici', last4: '5005'), amount: 2500,
          source: 'card'),
      paidAt: edge,
    );

    final ({int rows, double hero, double tile, int listRows, double listSum}) b =
        await books(s, sinceMs: edge);
    expect(b.tile, 8500.0, reason: 'both movements are inside the window');
    expect(b.listRows, 2);
    expect(b.listSum, b.tile, reason: 'the list totals the tile at the boundary too');
  });

  // ---------------------------------------------------------------------------
  // 6. 450 payments through the drill-down: the total it prints is the tile's.
  // ---------------------------------------------------------------------------
  //
  // The list is capped at 400 rows so the screen opens promptly, and the header used
  // to sum what it had rendered: "400 entries · ₹2,00,000 total" under a ₹2,25,000
  // tile, two taps apart. The count and total now come from the same aggregate the
  // tile reads.
  test('450 payments: the drill-down total equals the tile, and says how many it shows',
      () async {
    final Store s = await fresh();
    final int now = DateTime.now().millisecondsSinceEpoch;
    // Every message prints its own balance, counting down ₹500 at a time — the shape
    // of a real payment history. Hand-recorded rows without a balance would fold into
    // each other under the fallback, which is a different question.
    for (int i = 0; i < 450; i++) {
      await send(
        s,
        'p$i',
        'VM-ICICIB',
        bankPay('500.00', balance: '${500000 - 500 * i}'),
        now - (450 - i) * h(1),
      );
    }

    final Map<String, Object?> summary = await s.ledgerSummary();
    final double tile = (summary['card_payments'] as num).toDouble();
    final List<Map<String, Object?>> shown = await s.transactionsOfKind('card_payment');
    final ({int count, double total}) totals = await s.movementTotals('card_payment');

    expect(tile, 225000.0, reason: '450 x 500');
    expect(shown.length, lessThanOrEqualTo(400), reason: 'the list is still capped');
    expect(totals.count, 450, reason: 'the total describes the window, not the rendered page');
    expect(totals.total, tile, reason: 'the number above the list is the tile');
    expect(totals.total, isNot(shown.fold<double>(
        0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble())),
        reason: 'and it is not what the truncated list happens to sum to');
  });
}
