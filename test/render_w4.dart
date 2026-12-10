/// Throwaway: renders the Wave 4 screens to /home/ubuntu/projects/smsgrid-audit/shots.
/// Delete after use. Not *_test.dart, so `flutter test` ignores it.
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/senders_screen.dart';

import 'render_screens.dart' show loadFonts, wrap;

Future<AppState> seedAll({bool forSenders = false}) async {
  final Store store = await Store.open(path: inMemoryDatabasePath);
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  final dynamic decoded = jsonDecode(File('assets/seed.json').readAsStringSync());
  final List<dynamic> rows =
      decoded is List ? decoded : (decoded as Map<String, dynamic>)['messages'] as List<dynamic>;
  final int now = DateTime.now().millisecondsSinceEpoch;
  for (int i = 0; i < rows.length; i++) {
    final Map<String, dynamic> m = rows[i] as Map<String, dynamic>;
    await store.ingest(
      externalId: 'demo_$i',
      sender: (m['sender'] ?? '') as String,
      body: (m['body'] ?? '') as String,
      receivedAt: DateTime.tryParse((m['received_at'] ?? '') as String)?.millisecondsSinceEpoch ??
          now,
      read: i % 5 != 0,
      engine: engine,
    );
  }

  if (forSenders) {
    // One blocked, one archived, one muted-and-archived, so the list shows the
    // three states and the multi-flag case in one picture.
    final List<Map<String, Object?>> threads = await store.db.query(
      'threads',
      columns: <String>['id', 'address'],
      where: 'address NOT LIKE ? AND address NOT LIKE ?',
      whereArgs: <Object?>['%OTP%', 'AD-%'],
      limit: 3,
    );
    if (threads.isNotEmpty) await store.blockThread((threads[0]['id']! as num).toInt());
    if (threads.length > 1) {
      await store.setThreadFlags((threads[1]['id']! as num).toInt(), archived: true);
    }
    if (threads.length > 2) {
      await store.setThreadFlags((threads[2]['id']! as num).toInt(),
          muted: true, archived: true);
    }
  }
  return AppState(store: store, engine: engine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  Future<void> shoot(WidgetTester tester, String name, WidgetBuilder builder,
      {Size size = const Size(390, 844)}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(Builder(builder: builder), Skin.darkSkin));
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 80));
    }
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('/home/ubuntu/projects/smsgrid-audit/shots/$name.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('senders with every flag', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(() => seedAll(forSenders: true)))!;
    await shoot(tester, 'senders-w4', (_) => SendersScreen(state: state));
  });

  testWidgets('inbox with the archived pill', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(() => seedAll(forSenders: true)))!;
    await shoot(tester, 'inbox-w4', (_) => InboxScreen(state: state));
  });

  testWidgets('backup screen', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seedAll))!;
    await shoot(tester, 'backup-w4', (_) => BackupScreen(state: state));
  });
}
