/// The category and merchant drill-downs are capped at 200 rows, and their header
/// used to total what it had drawn.
///
/// `card_payment_list_test.dart` pinned that lie on the "Paid to cards" list. The
/// same shape existed two screens over: `transactions()` stops at 200 rows, so a
/// merchant with 300 payments showed the newest 200's total as if it were the whole.
/// `filteredTotals` is the aggregate the header must read instead, and this pins it
/// against real SQLite — including that it counts exactly the rows `transactions()`
/// would return if the cap were lifted.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;
const int kNow = 1796630400000; // 8 December 2026, 08:00 UTC
const int kHour = 3600000;

Future<Store> freshWithMerchant(int count, {double each = 100, int other = 0}) async {
  final String dir = Directory.systemTemp.createTempSync('w9_totals_').path;
  final Store s = await Store.open(path: '$dir/db.sqlite');
  addTearDown(() async {
    await s.close();
    try {
      Directory(dir).deleteSync(recursive: true);
    } catch (_) {}
  });
  for (int i = 0; i < count; i++) {
    await s.ingest(
      externalId: 'm$i',
      sender: 'VM-SWIGGY',
      // A distinct printed balance and a rupee amount, so every message is its own
      // movement rather than folding onto the one before it.
      body: 'Rs ${each.toStringAsFixed(2)} debited from A/c XX4321 at SWIGGY. '
          'Avl Bal INR ${900000 - each * i}.',
      receivedAt: kNow - (count - i) * kHour,
      engine: engine,
    );
  }
  // A second merchant, so the filter has something to exclude. Without these rows
  // "merchant = Swiggy" and "no merchant filter" return the same answer, and a test
  // that dropped the filter would still pass — which is a test that cannot fail.
  for (int i = 0; i < other; i++) {
    await s.ingest(
      externalId: 'o$i',
      sender: 'VM-ZOMATO',
      body: 'Rs 999.00 debited from A/c XX4321 at ZOMATO. '
          'Avl Bal INR ${800000 - 999 * i}.',
      receivedAt: kNow - (count + other - i) * kHour,
      engine: engine,
    );
  }
  return s;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  test('a merchant with 300 rows reports 300, not the 200 the list stops at', () async {
    // 25 Zomato rows exist alongside, so a merchant filter that did nothing would
    // return 325 and ₹32,975 — a shape this test can actually catch.
    final Store s = await freshWithMerchant(300, other: 25);
    final List<Map<String, Object?>> drawn = await s.transactions(merchant: 'Swiggy');
    final ({int count, double total}) all = await s.filteredTotals(merchant: 'Swiggy');

    expect(drawn, hasLength(200), reason: 'the list is capped so the screen opens fast');
    expect(all.count, 300, reason: 'the header must state the whole window, not the page');
    expect(all.total, 30000.0, reason: '300 rows at ₹100 is ₹30,000');
    expect(all.count, isNot(325),
        reason: 'the other merchant\'s 25 rows are not Swiggy\'s total');
    expect(all.total, isNot(20000.0),
        reason: 'the newest 200 rows is exactly the subset the old header described');
    expect(all.count, greaterThan(drawn.length),
        reason: 'this is the case defect 3 was: the list cannot be its own total');
  });

  test('a category filter agrees with the rows that same filter returns', () async {
    final Store s = await freshWithMerchant(5, each: 250);
    final List<Map<String, Object?>> drawn = await s.transactions(category: 'other');
    final ({int count, double total}) all = await s.filteredTotals(category: 'other');
    // Whatever the classifier chose, the aggregate must describe the same rows the
    // list draws. Comparing the two is the invariant; hard-coding the category would
    // tie this test to a classifier decision it is not about.
    expect(all.count, drawn.length,
        reason: 'the header count and the drawn rows come from one filter');
    expect(
      all.total,
      drawn.fold<double>(
        0,
        (double a, Map<String, Object?> r) => a + (r['amount']! as num).toDouble(),
      ),
      reason: 'below the cap, the aggregate and the drawn sum must agree to the rupee',
    );
  });

  test('a hidden message leaves both the list and the aggregate', () async {
    final Store s = await freshWithMerchant(3, each: 500);
    expect((await s.filteredTotals(merchant: 'Swiggy')).count, 3);
    // Hiding is this app's own soft delete: the row stays in the app's database but is
    // not live. A total that kept counting it would disagree with the list the owner
    // sees, and with the tile that opened this screen.
    final List<Map<String, Object?>> before = await s.transactions(merchant: 'Swiggy');
    final int midId = (before[before.length ~/ 2]['id']! as num).toInt();
    await s.deleteMessage(midId);
    final ({int count, double total}) after = await s.filteredTotals(merchant: 'Swiggy');
    expect(after.count, 2, reason: 'the hidden message no longer counts');
    expect(after.total, 1000.0);
    expect((await s.transactions(merchant: 'Swiggy')).length, 2,
        reason: 'and the list agrees');
  });
}
