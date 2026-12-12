/// Round nine: the fold and the reader must answer "is this one payment?" the same way,
/// and the window has to be the card's real statement period.
///
/// Round eight took `cycle_key` out of the fold's identity test and left it in
/// `_kPaymentOwnsCash`, so the writer folded by amount-and-distance while the reader
/// refused to pair anything filed under another statement. A confirmation one statement
/// over therefore counted as a second payment: ₹12,000 of "Paid to cards" above a −₹6,000
/// hero for one debit, with the card's own detail still reading one ₹6,000 payment.
///
/// The window itself started at 31 days and could only be lowered, so its documented
/// 62-day ceiling was dead code and a quarterly card's genuine 45-day-late confirmation
/// split in two. It is now the card's modal statement period, clamped 1–62 days, and it is
/// the *same expression* the reader uses.
///
/// Every test here builds its own temp-file database: `inMemoryDatabasePath` is one shared
/// database per process and AGENTS.md records twice that a fold test written on it can pass
/// with the bug restored.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';

late RulesEngine engine;

const int kDay = 86400000;
int h(num n) => (n * 3600000).round();
int d(int n) => n * kDay;

String bankPay(String amount, {String? balance, String acct = 'XX4321'}) =>
    'Rs $amount debited from A/c $acct towards ICICI Credit Card payment.'
    '${balance == null ? '' : ' Avl Bal INR $balance.'}';

String cardPay(String amount) =>
    'Payment of Rs $amount received on your ICICI Credit Card XX5005. Thank you.';

Future<Store> fresh() async {
  final String dir = Directory.systemTemp.createTempSync('w15_').path;
  final Store s = await Store.open(path: '$dir/db.sqlite');
  addTearDown(() async {
    await s.close();
    try {
      Directory(dir).deleteSync(recursive: true);
    } catch (_) {}
  });
  return s;
}

Future<void> send(Store s, String id, String sender, String body, int at) =>
    s.ingest(externalId: id, sender: sender, body: body, receivedAt: at, engine: engine);

Future<void> bill(Store s, String id, String amount, String dueDate, int at) => send(
      s,
      id,
      'AD-ICICIB',
      'Your ICICI Bank Credit Card XX5005 total amount due is Rs.$amount. '
      'Due date $dueDate.',
      at,
    );

/// Every surface one movement can reach, read at once.
///
/// `rows` is the table, `tile`/`hero`/`caption` are the Money screen's, `listRows`/`listSum`
/// the Movements list behind them, and `paid`/`outstanding` the card's own figures summed
/// the way the card detail sums them.
Future<
    ({
      int rows,
      List<String> cycles,
      double hero,
      double tile,
      int caption,
      int listRows,
      double listSum,
      double paid,
      List<Map<String, Object?>> payments,
    })> surfaces(Store s) async {
  final List<Map<String, Object?>> rows = await s.db.query('card_payments', orderBy: 'id');
  final Map<String, Object?> sum = await s.ledgerSummary();
  final List<Map<String, Object?>> list = await s.transactionsOfKind('card_payment');
  final List<Map<String, Object?>> card = await s.cardCycles();
  double paid = 0;
  final List<Map<String, Object?>> payments = <Map<String, Object?>>[];
  for (final Map<String, Object?> c in card) {
    final List<Map<String, Object?>> p =
        await s.cardPaymentsFor((c['id']! as num).toInt(), '${c['cycle_key']}');
    paid += paymentsTotal(p);
    payments.addAll(p);
  }
  return (
    rows: rows.length,
    cycles: rows.map((Map<String, Object?> r) => '${r['cycle_key']}').toList(),
    hero: (sum['cash_net']! as num).toDouble(),
    tile: (sum['card_payments']! as num).toDouble(),
    caption: (sum['count']! as num).toInt(),
    listRows: list.length,
    listSum: list.fold<double>(
        0, (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble()),
    paid: paid,
    payments: payments,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  // ===========================================================================
  // D9-1 — the reader and the fold use one identity rule.
  //
  // The visible symptom is the tile stating twice what the hero says, for one payment
  // whose confirmation was filed under the next statement. The fold was already right;
  // the reader was the half that still consulted `cycle_key`.
  // ===========================================================================
  group('R9 the reader and the fold use one identity rule', () {
    test('a confirmation filed under another statement cannot be counted twice', () async {
      // QA's D8-1, on one statement: a ₹6,000 debit 20 days before the due date and its
      // own confirmation 32 days later, so `_paymentCycleFor` files the second sighting
      // under a different bill. Round eight declined the fold (outside a 31-day window)
      // and the reader could not pair them either: tile ₹12,000, hero −₹6,000, 2 parsed.
      final Store s = await fresh();
      await bill(s, 'b_dec', '20,000', '25-12-2026',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      final int at = DateTime.utc(2026, 12, 5, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(32));

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        List<Map<String, Object?>> payments,
      }) b = await surfaces(s);

      expect(b.rows, 1,
          reason: 'one amount, one card, one statement period apart is one payment');
      expect(b.hero, -6000.0, reason: 'one debit left the account');
      expect(b.tile, 6000.0,
          reason: 'the tile may never state twice what the hero says once');
      expect(b.caption, 1, reason: 'the caption counts the list, which counts the tile');
      expect(b.listRows, 1);
      expect(b.listSum, 6000.0);
      expect(b.paid, 6000.0, reason: 'the card was paid once, and its detail says so');
      expect(b.payments, hasLength(1),
          reason: 'the card detail agrees with the tile about how many movements there are');
    });

    test('a hand-inserted cross-statement twin is not counted by any reader', () async {
      // The reader's own half, with the writer taken out of it: the row a round-eight
      // reader counted is inserted directly, filed under the next statement, owning no
      // cash. Every surface must still read one ₹6,000 payment.
      final Store s = await fresh();
      await bill(s, 'b_dec', '20,000', '25-12-2026',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      final Map<String, Object?> real =
          (await s.db.query('card_payments', orderBy: 'id')).single;
      await s.db.insert('card_payments', <String, Object?>{
        'card_id': real['card_id'],
        // The next statement, which is what `_paymentCycleFor` assigns a confirmation
        // 40 days after the debit.
        'cycle_key': '2027-01',
        'amount': 6000.0,
        'paid_at': at + d(40),
        'source': 'card',
        'dedupe_key': 'orphan_cross_statement',
        'message_id': real['message_id'],
        'balance': null,
        'balance_account': null,
        'cash_at': at + d(40),
        'cash_message_id': null,
      });

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        List<Map<String, Object?>> payments,
      }) b = await surfaces(s);

      expect(b.rows, 2, reason: 'both rows exist in the table');
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0,
          reason: 'a cash-less twin under another statement is still a duplicate');
      expect(b.caption, 1);
      expect(b.listRows, 1);
      expect(b.payments, hasLength(1),
          reason: 'and the card detail cannot count what the tile excludes');
    });

    test('two statements thirty days apart still count a real second payment', () async {
      // The control the fix must not break: a second real debit with its own balance,
      // thirty days after the first, is two movements even though it lands inside the
      // card's period. Identity here is the balance, which differs; the twin guard only
      // ever hides rows that own no cash.
      final Store s = await fresh();
      await bill(s, 'b_dec', '20,000', '25-12-2026',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit1', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm1', 'AD-ICICIB', cardPay('6,000'), at + h(2));
      await send(s, 'debit2', 'VM-ICICIB', bankPay('6,000.00', balance: '38,000'), at + d(30));
      await send(s, 'confirm2', 'AD-ICICIB', cardPay('6,000'), at + d(30) + h(2));

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        List<Map<String, Object?>> payments,
      }) b = await surfaces(s);

      expect(b.rows, 2, reason: 'two debits at two balances are two movements');
      expect(b.hero, -12000.0);
      expect(b.tile, 12000.0);
      expect(b.caption, 2);
      expect(b.listRows, 2);
      expect(b.paid, 12000.0);
    });
  });

  // ===========================================================================
  // D9-2 — the window is the card's own statement period, and the range is honest.
  //
  // Round eight started at 31 days and only lowered it: the 62-day ceiling was dead, a
  // quarterly card was bounded as if it billed monthly, and two statements either side of
  // a month end cut the window to a day.
  // ===========================================================================
  /// Three statements [gapDays] apart, as real dates: the day-of-month is carried into the
  /// right month, so gap 45 gives 5 Dec 2026, 19 Jan 2027, 5 Mar 2027. Carrying the day into
  /// one month (the first version's bug) produced two statements in the same month, which
  /// `card_bills` collapses to one row — one gap, no period, a test measuring nothing.
  Future<Store> cadence(int gapDays) async {
    final Store s = await fresh();
    final DateTime start = DateTime.utc(2026, 12, 5);
    for (int i = 0; i < 3; i++) {
      final DateTime due = DateTime.utc(2026, 12, 5 + gapDays * i);
      final String date = '${due.day.toString().padLeft(2, '0')}-'
          '${due.month.toString().padLeft(2, '0')}-${due.year}';
      await bill(s, 'st_$i', '30,000', date,
          start.subtract(const Duration(days: 30)).add(Duration(days: i)).millisecondsSinceEpoch);
    }
    final List<Map<String, Object?>> rows = await s.db.rawQuery(
        'SELECT cycle_key, due_at FROM card_bills ORDER BY due_at');
    expect(rows, hasLength(3),
        reason: 'the cadence must materialise three statements, not fewer: $rows');
    return s;
  }

  group('R9 the match window is the card\'s own statement period', () {
    test('one statement only: a 32-day-late confirmation is still one payment', () async {
      // QA's controlled family, without the bill that happened to save the tile: the
      // debit and its own confirmation, 32 days apart, on a card the parser has only one
      // statement for. Round eight read tile ₹12,000 over a −₹6,000 hero and 2 parsed.
      final Store s = await fresh();
      await bill(s, 'b_dec', '20,000', '25-12-2026',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(32));

      final Map<String, Object?> sum = await s.ledgerSummary();
      expect((await s.db.query('card_payments')).length, 1);
      expect((sum['card_payments'] as num).toDouble(), 6000.0);
      expect((sum['cash_net'] as num).toDouble(), -6000.0);
      expect((sum['count'] as num).toInt(), 1);
    });

    test('a quarterly card folds a genuine 45-day-late confirmation', () async {
      // A card billing every 90 days, three statements read so the cadence is a measured
      // period and not a single gap. The confirmation genuinely arrives 45 days after the
      // debit — inside the card's own period, so the rule says one movement — and round
      // eight's 31-day window split it into two rows, ₹12,000 over a −₹6,000 hero.
      final Store s = await cadence(90);
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(45));

      final Map<String, Object?> sum = await s.ledgerSummary();
      expect((await s.db.query('card_payments')).length, 1,
          reason: '45 days is inside a 90-day billing period');
      expect((sum['card_payments'] as num).toDouble(), 6000.0);
      expect((sum['cash_net'] as num).toDouble(), -6000.0);
      expect((sum['count'] as num).toInt(), 1);
    });

    test('a 45-day card gets a 45-day window, not 31', () async {
      // The clamp must not crush a real period back to the old default. Three statements 45
      // days apart, so the period is measured rather than inferred from one gap: a 45-day
      // confirmation folds, a 46-day one is a second payment.
      Future<int> rowsFor(int gap) async {
        final Store s = await cadence(45);
        final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
        await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
        await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(gap));
        return (await s.db.query('card_payments')).length;
      }

      expect(await rowsFor(45), 1, reason: 'inside the card\'s own 45-day period');
      expect(await rowsFor(46), 2, reason: 'outside it — losing two real payments is worse');
    });

    test('a monthly card still splits a confirmation a month after the debit', () async {
      // The other side of the bound, so the wider window cannot be "fixed" by widening it
      // forever: on a card billing every 31 days, a confirmation 32 days after its debit is
      // outside the card's own period and counts as a second movement. This is the
      // behaviour round eight had for the wrong reason (its 31-day default) and round nine
      // has for the right one.
      final Store s = await cadence(31);
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(32));

      expect((await s.db.query('card_payments')).length, 2,
          reason: 'past the card\'s own period is a second movement');
    });

    test('a revised due date cannot narrow the window permanently', () async {
      // QA's R1/H4 family: a bank line revises January's due date inside the same month,
      // which overwrites that month's row because `card_bills` is keyed by cycle. Round
      // eight took the *shortest* gap, so the window shrank to the revision's distance and
      // stayed there — no in-app action could widen it again. The modal gap ignores a
      // single odd row, so the real 31-day period survives.
      final Store s = await fresh();
      await bill(s, 'b_dec', '10,000', '05-12-2026',
          DateTime.utc(2026, 11, 5).millisecondsSinceEpoch);
      await bill(s, 'b_jan', '9,000', '05-01-2027',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      await bill(s, 'b_feb', '9,000', '05-02-2027',
          DateTime.utc(2027, 1, 5).millisecondsSinceEpoch);
      // The revision: the same January statement, due 20 Jan instead of 5 Jan.
      await bill(s, 'b_jan_rev', '9,000', '20-01-2027',
          DateTime.utc(2026, 12, 8).millisecondsSinceEpoch);

      // A genuine 29-day-late confirmation: inside the card's real 31-day period, outside
      // a 16-day window made from the revision.
      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(29));

      final Map<String, Object?> sum = await s.ledgerSummary();
      expect((await s.db.query('card_payments')).length, 1,
          reason: 'one revision is not a shorter billing cycle');
      expect((sum['card_payments'] as num).toDouble(), 6000.0);
    });

    test('the documented ceiling is reachable: a quarterly card gets the 62-day clamp',
        () async {
      // QA's T1/T2: bills 90 days apart returned a 31-day window because the function
      // could only lower the number. A 90-day period must reach the ceiling instead.
      Future<int> rowsFor(int gap) async {
        final Store s = await cadence(90);
        final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
        await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
        await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(gap));
        return (await s.db.query('card_payments')).length;
      }

      expect(await rowsFor(62), 1, reason: 'the 62-day ceiling is now reachable');
      expect(await rowsFor(63), 2,
          reason: 'beyond a quarter, a sighting is a different movement');
    });

    test('two genuine statements a day across a month end are not a one-day window',
        () async {
      // QA's K2 exactly: a bank moves a December due date to 1 January, so two *genuine*
      // statements fall one day apart and there is only one gap to take a mode from. Two
      // statements are not a billing period — with one gap there is no period to measure —
      // so the default applies and a two-day confirmation folds. At a one-day floor this
      // shape made the window a day and split one payment in two.
      final Store s = await fresh();
      await bill(s, 'b_dec', '10,000', '31-12-2026',
          DateTime.utc(2026, 11, 30).millisecondsSinceEpoch);
      await bill(s, 'b_jan', '10,000', '01-01-2027',
          DateTime.utc(2026, 12, 2).millisecondsSinceEpoch);

      final int at = DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(2));

      expect((await s.db.query('card_payments')).length, 1,
          reason: 'a two-day confirmation may never split, whatever the bills say');
    });

    test('a revised due date inside a month cannot shrink the window', () async {
      // QA's H4/R1 exactly. `card_bills` is keyed by cycle, so a bank line revising
      // December's due date from 5 Dec to 25 Dec *replaces* that row — it does not add one.
      // The materialised gaps become 11 days (25 Dec → 5 Jan) and 31 days (5 Jan → 5 Feb).
      // The shortest read took the 11, so a genuine 20-day-late confirmation split forever
      // and no in-app action could widen it. The modal read breaks the 1–1 tie toward the
      // larger gap and keeps the card's real 31-day period.
      final Store s = await fresh();
      await bill(s, 'b_dec', '10,000', '05-12-2026',
          DateTime.utc(2026, 11, 5).millisecondsSinceEpoch);
      await bill(s, 'b_jan', '9,000', '05-01-2027',
          DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
      await bill(s, 'b_feb', '9,000', '05-02-2027',
          DateTime.utc(2027, 1, 5).millisecondsSinceEpoch);
      await bill(s, 'b_dec_rev', '10,000', '25-12-2026',
          DateTime.utc(2026, 12, 1).millisecondsSinceEpoch);

      final List<Map<String, Object?>> stored = await s.db
          .rawQuery('SELECT cycle_key, due_at FROM card_bills ORDER BY due_at');
      expect(stored, hasLength(3),
          reason: 'the revision replaces December\'s row; it does not add one: $stored');

      final int at = DateTime.utc(2026, 12, 10, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + d(20));

      expect((await s.db.query('card_payments')).length, 1,
          reason: 'a 20-day confirmation is inside the card\'s real 31-day period, and a '
              'revised due date is not a shorter billing cycle');
    });
  });
}
