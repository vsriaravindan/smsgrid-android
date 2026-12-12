import shutil, os, subprocess

ROOT = "/home/ubuntu/projects/smsgrid-app"
OUT = "/home/ubuntu/projects/smsgrid-audit/evidence-r8"

SHOT = r"""library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/design.dart';

import 'render_screens.dart' as render;

/// A ₹20,000 statement, one real ₹10,000 payment the bank reported, and the cash-less
/// duplicate the fold must never write. The card's headline says ₹10,000 is still owed.
Future<Store> fixture() async {
  final String dir = Directory.systemTemp.createTempSync('shot_').path;
  final Store s = await Store.open(path: '$dir/db.sqlite');
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final int payDay = DateTime.utc(2026, 12, 20, 10).millisecondsSinceEpoch;
  await s.ingest(
    externalId: 'bill',
    sender: 'AD-ICICIB',
    body: 'Your ICICI Bank Credit Card XX5005 total amount due is Rs.20,000. '
        'Due date 25-12-2026.',
    receivedAt: DateTime.utc(2026, 12, 5).millisecondsSinceEpoch,
    engine: engine,
  );
  await s.ingest(
    externalId: 'debit',
    sender: 'VM-ICICIB',
    body: 'Rs 10,000.00 debited from A/c XX4321 towards ICICI Credit Card payment. '
        'Avl Bal INR 44,000.',
    receivedAt: payDay,
    engine: engine,
  );
  final Map<String, Object?> real = (await s.db.query('card_payments')).single;
  await s.db.insert('card_payments', <String, Object?>{
    'card_id': real['card_id'],
    'cycle_key': real['cycle_key'],
    'amount': 10000.0,
    'paid_at': payDay + 3 * 3600000,
    'source': 'card',
    'dedupe_key': 'orphan_shot',
    'message_id': real['message_id'],
    'balance': null,
    'balance_account': null,
    'cash_at': payDay + 3 * 3600000,
    'cash_message_id': null,
  });
  return s;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await render.loadFonts();
  });

  testWidgets('card detail with a cash-less duplicate', (WidgetTester tester) async {
    tester.view.physicalSize = render.kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final Store s = (await tester.runAsync(fixture))!;
    final AppState state = AppState(store: s, engine:
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync()));
    final Map<String, Object?> row = (await tester.runAsync(() => s.cardCycles()))!.single;

    await tester.pumpWidget(render.wrap(
      CardDetailScreen(state: state, row: row),
      Skin.darkSkin,
    ));
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 80));
    }

    // The sentences the owner reads, printed so the shot can be checked against them.
    for (final Text t in tester.widgetList<Text>(find.byType(Text))) {
      if ((t.data ?? '').isNotEmpty) print('DRAWN ${t.data}');
    }

    await expectLater(find.byType(MaterialApp), matchesGoldenFile(GOLDEN));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
"""


def shoot(name):
    work = f"/home/ubuntu/.hermes/cache/scratch/shot_{name}"
    shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(ROOT, work, ignore=shutil.ignore_patterns("build", ".git", "android", "linux"))
    if name == "prefix":
        old = subprocess.run(
            ["git", "show", "72674f3:lib/src/data/store.dart"],
            cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout
        open(os.path.join(work, "lib/src/data/store.dart"), "w").write(old)
    open(os.path.join(work, "test/r8_shot_test.dart"), "w").write(
        SHOT.replace("GOLDEN", f"'goldens/r8-card-detail-{name}.png'")
    )
    env = dict(os.environ)
    env["PATH"] = "/home/ubuntu/flutter/bin:" + env.get("PATH", "")
    env["TZ"] = "UTC"
    proc = subprocess.run(
        ["/home/ubuntu/flutter/bin/flutter", "test", "test/r8_shot_test.dart", "--update-goldens"],
        cwd=work, capture_output=True, text=True, env=env, timeout=900,
    )
    out = proc.stdout + proc.stderr
    print(f"=== {name} exit={proc.returncode}")
    for line in out.splitlines():
        if line.startswith("DRAWN"):
            print("  ", line)
    src = os.path.join(work, f"test/goldens/r8-card-detail-{name}.png")
    if os.path.exists(src):
        shutil.copy(src, os.path.join(OUT, f"r8-card-detail-{name}.png"))
        print("   shot:", os.path.join(OUT, f"r8-card-detail-{name}.png"))
    else:
        print("   NO SHOT", out.strip().splitlines()[-3:])


os.makedirs(OUT, exist_ok=True)
shoot("prefix")
shoot("fixed")
