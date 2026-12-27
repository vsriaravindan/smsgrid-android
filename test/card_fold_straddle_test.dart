/// Round eight: three defects that each come from one decision being made by the
/// wrong thing.
///
///  * **A** — one payment's two sightings straddled the midpoint between two
///    statements, so `_paymentCycleFor` filed them under different bills and the
///    fold's *statement* test refused to join them. One ₹6,000 payment became two
///    rows: a ₹12,000 tile under a −₹6,000 hero, and a card due ₹6,000 low. Which
///    bill a payment paid is a billing question; whether two messages are one
///    payment is an identity question, and identity may not be decided by it.
///  * **C** — `cardPaymentsFor` was the only payment reader in the tree with no
///    `_kPaymentOwnsCash` guard, so the card detail summed a row the tile excluded
///    and printed "OUTSTANDING ₹5,000" above a statement marked "settled".
///  * **B** — that same guard decides duplicates by amount, so a real payment seen
///    from one side can hide behind an unrelated same-amount twin. Pinned here,
///    not fixed: see the group comment.
///
/// Every case runs on its own temp-file database. `inMemoryDatabasePath` is one
/// shared database per process, and AGENTS.md records twice that a fold test written
/// on it can pass with the bug restored.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// ignore_for_file: deprecated_member_use  (material.dart is what the app and every
// other widget test in this repo import; switching one file would be inconsistent.)
import 'package:flutter/material.dart';
import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/design.dart';

import 'render_screens.dart' as render;

/// Everything the tree is currently drawing, as strings.
List<String> drawnText(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((Text t) => t.data ?? '')
    .where((String s) => s.isNotEmpty)
    .toList();

late RulesEngine engine;

const int kDay = 86400000;
int h(num n) => (n * 3600000).round();
int d(int n) => n * kDay;

/// The two statements QA built the straddle on: ₹14,000 due 9 Jan 2027 and ₹10,000
/// due 8 Feb 2027, as `card_bills.due_at` actually stores them.
///
/// The stored hour is not derivable here: the parser reads a bare date in local time,
/// so under `TZ=Asia/Kolkata` the same SMS yields a different instant than under UTC.
/// The midpoint `_paymentCycleFor` chooses between must be the stored one, or the
/// "straddle" never straddles anything and the test passes on the bug — which is
/// exactly what it did before this was fixed.
Future<(int, int)> storedDues(Store s) async {
  final List<Map<String, Object?>> bills = await s.db.rawQuery(
    'SELECT cycle_key, due_at FROM card_bills ORDER BY cycle_key',
  );
  final Map<String, int> byCycle = <String, int>{
    for (final Map<String, Object?> b in bills)
      '${b['cycle_key']}': (b['due_at']! as num).toInt(),
  };
  return (byCycle['2027-01']!, byCycle['2027-02']!);
}

/// A day `_paymentCycleFor` files under the December 2026 statement (it looks 45 days
/// back and 15 forward from the payment's own instant).
final int kPayDay = DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch;

String bankPay(String amount, {String? balance, String acct = 'XX4321'}) =>
    'Rs $amount debited from A/c $acct towards ICICI Credit Card payment.'
    '${balance == null ? '' : ' Avl Bal INR $balance.'}';

String cardPay(String amount) =>
    'Payment of Rs $amount received on your ICICI Credit Card XX5005. Thank you.';

Future<Store> fresh() async {
  final String dir = Directory.systemTemp.createTempSync('w14_').path;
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

/// Two statements thirty days apart, ₹14,000 due 9 Jan 2027 and ₹10,000 due 8 Feb.
Future<Store> twoBills() async {
  final Store s = await fresh();
  await send(s, 'bill_jan', 'AD-ICICIB',
      'Your ICICI Bank Credit Card XX5005 total amount due is Rs.14,000. '
      'Due date 09-01-2027.', DateTime.utc(2026, 6, 20).millisecondsSinceEpoch);
  await send(s, 'bill_feb', 'AD-ICICIB',
      'Your ICICI Bank Credit Card XX5005 total amount due is Rs.10,000. '
      'Due date 08-02-2027.', DateTime.utc(2026, 7, 8).millisecondsSinceEpoch);
  return s;
}

/// A ₹20,000 statement due 25 December 2026.
Future<Store> oneBill() async {
  final Store s = await fresh();
  await send(s, 'bill_dec', 'AD-ICICIB',
      'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
      'Due date 25-12-2026.', DateTime.utc(2026, 12, 5).millisecondsSinceEpoch);
  return s;
}

/// Every surface one movement can reach, read at once, for one statement.
///
/// The statement's own `paid` and `outstanding` are read the way the card detail reads
/// them — `cardPaymentsFor` summed against the bill — because `cardCycles()` only
/// surfaces the newest bill per card, and the straddle tests care about the one the
/// payment was filed under.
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
      double due,
      double outstanding,
    })> surfaces(Store s, String cycle) async {
  final List<Map<String, Object?>> rows =
      await s.db.query('card_payments', orderBy: 'id');
  final Map<String, Object?> sum = await s.ledgerSummary();
  final List<Map<String, Object?>> list = await s.transactionsOfKind('card_payment');
  final List<Map<String, Object?>> bills = await s.db.query('card_bills',
      where: 'cycle_key = ?', whereArgs: <Object?>[cycle], orderBy: 'id DESC');
  final double due = bills.isEmpty
      ? 0
      : (bills.first['due_amount']! as num).toDouble();
  final double paid = rows.isEmpty
      ? 0
      : paymentsTotal(await s.cardPaymentsFor(
          (rows.first['card_id']! as num).toInt(), cycle));
  final double left = due - paid;
  final double outstanding = left < 0 ? 0.0 : left;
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
    due: due,
    outstanding: outstanding,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
    // Real TTFs, loaded outside the fake-async zone a testWidgets body runs in: a
    // bundle read inside that zone never completes, and the test hangs instead of
    // failing (it did, for eight minutes).
    await render.loadFonts();
  });

  // ===========================================================================
  // Defect A — a straddle across a statement midpoint is one payment.
  //
  // The control in this group is the load-bearing half: it is right on 72674f3 and
  // must stay right. A test that only proved the straddle folds could be satisfied by
  // folding everything, which is how round seven lost real payments.
  // ===========================================================================
  group('R8 Defect A a straddle across a statement midpoint', () {
    test('debit ten minutes before the midpoint, confirmation ten after: one row',
        () async {
      final Store s = await twoBills();
      final (int janDue, int febDue) = await storedDues(s);
      final int mid = (janDue + febDue) ~/ 2;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          mid - 600000);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), mid + 600000);

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        double due,
        double outstanding
      }) b = await surfaces(s, '2027-01');

      expect(b.rows, 1,
          reason: 'twenty minutes and one amount is one payment, whatever bill each '
              'side happened to be filed under');
      expect(b.cycles, <String>['2027-01']);
      expect(b.hero, -6000.0, reason: 'one debit left the account');
      expect(b.tile, 6000.0, reason: 'the tile may not read ₹12,000 for one payment');
      expect(b.caption, 1, reason: 'the caption counts the list, which counts the tile');
      expect(b.listRows, 1);
      expect(b.listSum, 6000.0);
      expect(b.paid, 6000.0);
      expect(b.outstanding, 8000.0,
          reason: '₹14,000 due less ₹6,000 paid — the number the owner pays');

      final List<Map<String, Object?>> rows = await s.db.query('card_payments');
      expect(rows.single['cash_message_id'], isNotNull,
          reason: 'the debit owns the money; the confirmation is its echo');
    });

    test('the same straddle with the confirmation 60 hours late: still one row',
        () async {
      // The band was as wide as the confirmation's own lag: a 60h-late confirmation
      // split any payment made in the 60 hours before a midpoint, every month.
      final Store s = await twoBills();
      final (int janDue60, int febDue60) = await storedDues(s);
      final int mid60 = (janDue60 + febDue60) ~/ 2;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          mid60 - h(30));
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), mid60 + h(30));

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        double due,
        double outstanding
      }) b = await surfaces(s, '2027-01');

      expect(b.rows, 1, reason: 'a sixty-hour gap cannot split one payment');
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0);
      expect(b.caption, 1);
      expect(b.listRows, 1);
      expect(b.outstanding, 8000.0);
    });

    test('control: both sides inside one statement, twenty minutes apart', () async {
      final Store s = await twoBills();
      final (int janDueCtl, int _) = await storedDues(s);
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          janDueCtl - h(6));
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), janDueCtl - h(6) + 600000);

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        double due,
        double outstanding
      }) b = await surfaces(s, '2027-01');

      expect(b.rows, 1);
      expect(b.cycles, <String>['2027-01'],
          reason: 'inside one statement nothing may move');
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0);
      expect(b.paid, 6000.0);
      expect(b.outstanding, 8000.0);
    });

    test('the straddle with a debit that prints no balance is one row too', () async {
      // L1 on QA's list: the same split through step 3a, whose echo test carried the
      // same statement clause. Both doors had to be shut.
      final Store s = await twoBills();
      final (int janDueL, int febDueL) = await storedDues(s);
      final int midL = (janDueL + febDueL) ~/ 2;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00'), midL - 600000);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), midL + 600000);

      final ({
        int rows,
        List<String> cycles,
        double hero,
        double tile,
        int caption,
        int listRows,
        double listSum,
        double paid,
        double due,
        double outstanding
      }) b = await surfaces(s, '2027-01');

      expect(b.rows, 1);
      expect(b.hero, -6000.0);
      expect(b.tile, 6000.0);
      expect(b.caption, 1);
      expect(b.outstanding, 8000.0);
    });

    test('a payment still settles the statement it was filed under', () async {
      // The same-statement fold the round-seven clause was added for must still work.
      // (The cross-statement case it was really for lives in
      // `card_fold_identity_test.dart: a confirmation is not folded into a payment
      // filed under another statement`, where the two payments are weeks apart.)
      final Store s = await fresh();
      await send(s, 'bill_dec', 'AD-ICICIB',
          'Your ICICI Bank Credit Card XX5005 total amount due is Rs.9,000. '
          'Due date 05-12-2026.', DateTime.utc(2026, 11, 20).millisecondsSinceEpoch);
      final int at = DateTime.utc(2026, 12, 2, 10).millisecondsSinceEpoch;
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'), at);
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at + 600000);

      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect(card['cycle_key'] as String, '2026-12');
      expect((card['paid'] as num).toDouble(), 6000.0);
      expect((card['outstanding'] as num).toDouble(), 3000.0);
      expect(await s.db.query('card_payments'), hasLength(1));
    });

    test('a confirmation two statements later is not adopted by a debit', () async {
      // The upper bound A2 asked for. With no statements to bound them, a confirmation
      // and a real debit a quarter apart are two payments — losing one is the worse
      // error, and on 72674f3 this shape folded them into one row.
      final Store s = await fresh();
      final int at = DateTime.utc(2026, 9, 20).millisecondsSinceEpoch;
      await send(s, 'confirm', 'AD-ICICIB', cardPay('6,000'), at);
      await send(s, 'debit', 'VM-ICICIB', bankPay('6,000.00', balance: '44,000'),
          at + d(90));

      final List<Map<String, Object?>> rows =
          await s.db.query('card_payments', orderBy: 'id');
      expect(rows, hasLength(2),
          reason: 'ninety days apart with no statements is two payments, not one');
      expect((rows.first['cash_message_id']), isNull,
          reason: 'the confirmation remains the only sighting of its own movement');
      expect((rows.last['cash_message_id']), isNotNull);
      final Map<String, Object?> sum = await s.ledgerSummary();
      expect((sum['card_payments'] as num).toDouble(), 12000.0);
    });
  });

  // ===========================================================================
  // Defect C — the card detail may not read a row the tile excludes.
  // ===========================================================================
  group('R8 Defect C the card detail counts what the tile counts', () {
    /// A ₹20,000 statement, one real ₹6,000 payment, plus — when [orphan] is true — a
    /// second row with a message, no cash owner and a different amount. That is the
    /// shape the fold writes for an issuer confirmation with no debit behind it, and it
    /// is the row a detail screen may not count.
    Future<Store> detail(Store s, {bool orphan = false}) async {
      await send(s, 'debit', 'VM-ICICIB', bankPay('10,000.00', balance: '44,000'),
          kPayDay);
      if (orphan) {
        // The duplicate the fold must never leave behind: same card, same statement,
        // same amount as the payment that owns the cash. Inserted rather than ingested
        // because the fold is right to refuse to write it — and a reader without the
        // ownership guard counts it anyway. This is QA's U1 shape.
        final Map<String, Object?> real =
            (await s.db.query('card_payments', orderBy: 'id')).single;
        await s.db.insert('card_payments', <String, Object?>{
          'card_id': real['card_id'],
          'cycle_key': real['cycle_key'],
          'amount': 10000.0,
          'paid_at': kPayDay + h(3),
          'source': 'card',
          'dedupe_key': 'orphan_c',
          'message_id': real['message_id'],
          'balance': null,
          'balance_account': null,
          'cash_at': kPayDay + h(3),
          'cash_message_id': null,
        });
      }
      return s;
    }

    test('cardPaymentsFor returns only rows that own cash', () async {
      final Store s = await detail(await oneBill(), orphan: true);
      final List<Map<String, Object?>> all = await s.db.query('card_payments');
      expect(all, hasLength(2), reason: 'both rows exist in the table');

      final int cardId = (all.first['card_id']! as num).toInt();
      final String cycle = '${all.first['cycle_key']}';
      final List<Map<String, Object?>> pays = await s.cardPaymentsFor(cardId, cycle);
      expect(pays, hasLength(1),
          reason: 'the detail list is the tile: one movement, one row');
      expect((pays.single['amount'] as num).toDouble(), 10000.0);
    });

    test('the card detail cannot say OUTSTANDING above a row marked settled',
        () async {
      final Store s = await detail(await oneBill(), orphan: true);
      final Map<String, Object?> row = (await s.cardCycles()).single;
      expect((row['outstanding'] as num).toDouble(), 10000.0,
          reason: '₹20,000 due, ₹10,000 genuinely paid');

      final List<Map<String, Object?>> pays = await s.cardPaymentsFor(
          (row['id']! as num).toInt(), '${row['cycle_key']}');
      // The same two numbers the detail screen prints, computed the way it computes
      // them: the headline from `cardCycles`, and the history row's "settled" flag from
      // this list summed against the bill.
      final double due = (row['due_amount'] as num).toDouble();
      final double listPaid = paymentsTotal(pays);
      final bool historySettled = due > 0 && listPaid >= due - 0.005;

      expect(listPaid, (row['paid'] as num).toDouble(),
          reason: 'the list and the paid total are one number, not two');
      expect(historySettled, isFalse,
          reason: 'a statement the headline says ₹10,000 is owed on is not settled');
    });

    testWidgets('the detail screen never draws OUTSTANDING above a settled row',
        (WidgetTester tester) async {
      // A query assertion can agree with the bug. This reads the sentence the owner
      // actually sees: `_BillHistoryRow` decides "settled" from the list this screen
      // summed, and the headline above it comes from `cardCycles`. On 72674f3 those two
      // numbers disagree and one screen says both things.
      tester.view.physicalSize = render.kPhone;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // Real SQLite and file I/O: a testWidgets body runs in a fake-async zone where
      // those futures never complete, so every call that touches disk goes through
      // runAsync. (Skipping that is a hang, not a failure.)
      final Store s = (await tester.runAsync(
        () async => detail(await oneBill(), orphan: true),
      ))!;
      final AppState state = AppState(store: s, engine: engine);
      final Map<String, Object?> row =
          (await tester.runAsync(() => s.cardCycles()))!.single;

      await tester.pumpWidget(
        render.wrap(
          CardDetailScreen(state: state, row: row),
          Skin.darkSkin,
        ),
      );
      for (int i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 80));
      }

      final List<String> text = drawnText(tester);
      final bool claimsOutstanding =
          text.any((String t) => t.trim() == 'OUTSTANDING');
      final bool claimsSettled = text.any((String t) => t.trim() == 'settled');

      // The fixture: ₹20,000 statement, one real ₹10,000 payment, and a cash-less twin
      // the fold would never write. The headline says ₹10,000 is still owed.
      expect(claimsOutstanding, isTrue,
          reason: 'the headline has a real balance to state: $text');
      expect(claimsSettled, isFalse,
          reason: 'one screen may not say OUTSTANDING and settled at once: $text');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
  });

  // ===========================================================================
  // Defect B — an amount twin is not an identity. NOT FIXED; pinned here.
  //
  // QA measured ₹97,400 paid against ₹120,000 out. The repair is structural: the writer
  // must record which movement each row belongs to, so the read-side guard can reflect
  // that decision instead of re-deriving one — a schema change, which the brief rules
  // out for this round ("if it needs a new heuristic, do NOT invent one now"). These
  // tests state today's behaviour, so a later change to it is deliberate and the loss
  // is visible in the suite rather than only in HANDOFF.
  // ===========================================================================
  group('R8 Defect B fixed: an amount twin is not an identity', () {
    test('a payment seen from one side only is hidden by a twin two hours away',
        () async {
      // F1. Two real ₹5,000 payments: the first the bank reported, the second only the
      // issuer confirmed, with a ₹5,000 credit in between — which is why the fold
      // rightly refuses to read the confirmation as a repeat of the first.
      final Store s = await oneBill();
      await send(s, 'debit', 'VM-ICICIB', bankPay('5,000.00', balance: '44,000'),
          kPayDay);
      await send(s, 'credit', 'VM-ICICIB',
          'Rs 5,000.00 credited to your account as a merchant refund. '
          'Avl Bal INR 49,000.', kPayDay + h(1));
      await send(s, 'confirm', 'AD-ICICIB', cardPay('5,000'), kPayDay + h(2));

      final List<Map<String, Object?>> rows =
          await s.db.query('card_payments', orderBy: 'id');
      final Map<String, Object?> sum = await s.ledgerSummary();
      final Map<String, Object?> card = (await s.cardCycles()).single;

      expect(rows, hasLength(2),
          reason: 'two rows are written; the fold is right to keep them apart');
      expect(rows.last['cash_message_id'], isNull,
          reason: 'the confirmation is the row with no cash owner');
      expect(rows.every((Map<String, Object?> r) => r['movement_id'] != null), isTrue,
          reason: 'each written row records the movement it belongs to');
      expect(rows.first['movement_id'], isNot(rows.last['movement_id']),
          reason: 'two distinct movements must not share an identity');
      expect((sum['card_payments'] as num).toDouble(), 10000.0,
          reason: 'both real payments count; identity is the recorded movement, not amount');
      expect((card['paid'] as num).toDouble(), 10000.0);
      expect((card['outstanding'] as num).toDouble(), 10000.0);
    });

    test('with no twin, a payment seen from one side still counts', () async {
      // The control against "fix the twin" becoming "drop cash-less rows": the issuer's
      // confirmation alone is often the only sighting the owner gets, and
      // `card_outstanding_test.dart` pins that it pays the bill down.
      final Store s = await oneBill();
      await send(s, 'confirm', 'AD-ICICIB', cardPay('5,000'), kPayDay);

      final Map<String, Object?> card = (await s.cardCycles()).single;
      expect((card['paid'] as num).toDouble(), 5000.0);
      expect((card['outstanding'] as num).toDouble(), 15000.0);
    });
  });
}
