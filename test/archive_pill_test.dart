/// The Archived pill: present, counted, and it actually changes the list.
///
/// The pill sits at the end of a horizontally scrolling row, so a screenshot at
/// phone width cuts it off — which is exactly why this asserts on the widget tree
/// instead of a picture. If the pill renders but does nothing, the archive is
/// still a place mail goes to die.
library;

// ignore_for_file: deprecated_member_use

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  testWidgets('the inbox offers an Archived pill that shows archived mail', (
    WidgetTester tester,
  ) async {
    late AppState state;
    await tester.runAsync(() async {
      final Store store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int now = DateTime.now().millisecondsSinceEpoch;

      await store.ingest(
        externalId: 'sms_keep',
        sender: 'VM-HDFCBK',
        body: 'Rs 500.00 debited from A/c XX4321 at CAFE. Avl Bal INR 9,500.',
        receivedAt: now - 60000,
        engine: engine,
      );
      await store.ingest(
        externalId: 'sms_arch',
        sender: 'AD-SALE',
        body: 'Mega sale this weekend. Hurry.',
        receivedAt: now - 120000,
        engine: engine,
      );
      final int saleId = ((await store.db.query('threads',
              where: 'address = ?', whereArgs: <Object?>['AD-SALE']))
          .single['id']! as num)
          .toInt();
      await store.setThreadFlags(saleId, archived: true);

      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(skin: Skin.darkSkin, child: InboxScreen(state: state)),
      ),
    );
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }

    // The pill row scrolls horizontally and only builds what is visible, so the
    // Archived pill at the end is not in the tree until it is scrolled to. That
    // is a real reachability cost — it sits past Starred — but it is a scrolling
    // row rather than a dead end, so scroll and assert.
    await tester.scrollUntilVisible(
      find.text('Archived'),
      120,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pump(const Duration(milliseconds: 60));

    expect(find.text('Archived'), findsOneWidget,
        reason: 'the archive has to be reachable from the list it is missing from');

    // The archived sender is not in the default list.
    expect(find.textContaining('Mega sale'), findsNothing);

    // Tapping it shows exactly that mail.
    await tester.tap(find.text('Archived'));
    for (int i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(find.textContaining('Mega sale'), findsOneWidget,
        reason: 'archived mail must be reachable, or archive is a delete');
    expect(find.textContaining('Rs 500.00'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}
