/// SMS export/import: formats, previews, dedupe, rebuild and the screen seam.
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_export.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/messages_export_screen.dart';


late RulesEngine engine;
late String rulesJson;

Future<Store> tempStore(String name) async {
  final Directory dir = await Directory.systemTemp.createTemp('smsx_$name');
  addTearDown(() => dir.delete(recursive: true));
  final Store s = await Store.open(path: '${dir.path}/t.db');
  addTearDown(s.close);
  return s;
}

const List<ExportedSms> kSample = <ExportedSms>[
  ExportedSms(
    sender: 'VM-HDFCBK',
    body: 'Rs 250 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
    receivedAt: 1798200000000,
    direction: 'in',
    read: true,
    starred: true,
    sim: 'SIM 1',
    category: 'transaction',
  ),
  ExportedSms(
    sender: 'VM-HDFCBK',
    body: '482913 is your OTP for net banking login. Valid for 10 minutes.',
    receivedAt: 1798203600000,
    direction: 'in',
    read: false,
    starred: false,
    sim: 'SIM 2',
    category: 'transaction',
  ),
  ExportedSms(
    sender: '+919845012345',
    body: 'Dinner at 8? "Usual" place,\nsee you & thanks',
    receivedAt: 1798207200000,
    direction: 'out',
    read: true,
    starred: false,
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    rulesJson = File('assets/rules.json').readAsStringSync();
    engine = RulesEngine.fromJsonString(rulesJson);
  });

  group('JSON codec', () {
    test('round-trips every field including quotes, newlines and unicode', () {
      final String encoded = encodeSmsJson(kSample);
      final List<ExportedSms> back = decodeSmsJson(encoded);
      expect(back, hasLength(kSample.length));
      for (int i = 0; i < kSample.length; i++) {
        expect(back[i].sender, kSample[i].sender);
        expect(back[i].body, kSample[i].body);
        expect(back[i].receivedAt, kSample[i].receivedAt);
        expect(back[i].direction, kSample[i].direction);
        expect(back[i].read, kSample[i].read);
        expect(back[i].starred, kSample[i].starred);
        expect(back[i].sim, kSample[i].sim);
        expect(back[i].category, kSample[i].category);
      }
      expect(smsImportExternalId(back[0]), smsImportExternalId(kSample[0]));
      expect(smsImportExternalId(back[0]), isNot(smsImportExternalId(back[1])));
    });

    test('rejects wrong kinds, newer versions and broken JSON clearly', () {
      expect(
        () => decodeSmsJson('{"app":"smsgrid","kind":"backup","version":1,"messages":[]}'),
        throwsA(isA<SmsExportFormatException>().having(
            (SmsExportFormatException e) => e.message, 'message', contains('not an SMSGrid message export'))),
      );
      expect(
        () => decodeSmsJson('{"app":"smsgrid","kind":"sms-export","version":9,"messages":[]}'),
        throwsA(isA<SmsExportFormatException>().having(
            (SmsExportFormatException e) => e.message, 'message', contains('newer version'))),
      );
      expect(() => decodeSmsJson('{not json'), throwsA(isA<SmsExportFormatException>()));
    });
  });

  group('CSV codec', () {
    test('round-trips commas, quotes and newlines', () {
      final String csv = encodeSmsCsv(kSample);
      expect(csv.split('\n').first,
          'sender,date,direction,read,starred,sim,category,body');
      final SmsImportBundle b = parseSmsImport(csv);
      expect(b.format, 'SMSGrid CSV');
      expect(b.messages, hasLength(3));
      expect(b.messages[2].body, kSample[2].body);
      expect(b.messages[0].receivedAt, kSample[0].receivedAt);
      expect(b.messages[0].sim, 'SIM 1');
      expect(b.messages[1].read, isFalse);
      expect(b.messages[2].direction, 'out');
      expect(b.messages[0].starred, isTrue);
    });

    test('the transactions CSV is named as such, not silently imported', () {
      const String tx = 'date,direction,kind,amount,currency,merchant,category,account,bank,instrument,balance,available_limit,due_amount,cash_flow,source\n'
          '2026-12-26T21:00:35.000,credit,income,10.16,INR,Zomato Money,food,,,unknown,,,,0,VA-ZOMATO-S\n';
      expect(
        () => parseSmsImport(tx),
        throwsA(isA<SmsExportFormatException>().having(
            (SmsExportFormatException e) => e.message, 'message',
            allOf(contains('transactions CSV'), contains('no SMS text')))),
      );
    });

    test('an unrelated CSV is rejected', () {
      expect(() => parseSmsImport('a,b,c\n1,2,3\n'),
          throwsA(isA<SmsExportFormatException>()));
      expect(() => parseSmsImport('   '), throwsA(isA<SmsExportFormatException>()));
    });
  });

  group('SMS Backup & Restore XML', () {
    const String xml = '''<?xml version='1.0' encoding='UTF-8' standalone='yes' ?>
<smses count="3">
  <sms protocol="0" address="VM-HDFCBK" date="1798200000000" type="1" subject="null" body="Rs 250 &amp; tax &#8377; debited &quot;now&quot;" toa="null" sc_toa="null" service_center="null" read="1" status="-1" locked="0" />
  <sms address="+919845012345" date="1798203600000" type="2" body="See you&#x20B9; at 8" read="0" />
  <sms address="bad" type="1" body="no date" />
  <mms address="foo" date="1" />
</smses>''';

    test('reads bodies, entities, direction and read; counts malformed rows', () {
      final SmsImportBundle b = parseSmsImport(xml);
      expect(b.format, 'SMS Backup & Restore XML');
      expect(b.messages, hasLength(2));
      expect(b.ignored, 1);
      expect(b.messages[0].body, 'Rs 250 & tax ₹ debited "now"');
      expect(b.messages[0].direction, 'in');
      expect(b.messages[0].read, isTrue);
      expect(b.messages[1].body, 'See you₹ at 8');
      expect(b.messages[1].direction, 'out');
      expect(b.messages[1].read, isFalse);
      expect(decodeXmlEntities('&lt;a&gt;&apos;'), "<a>'");
    });
  });

  group('store export / preview / import', () {
    test('export skips hidden rows and keeps sent/starred/read/SIM', () async {
      final Store s = await tempStore('export');
      await s.ingest(
        externalId: 'in1',
        sender: 'VM-HDFCBK',
        body: 'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
        receivedAt: 1798200000000,
        read: true,
        sim: 'SIM 2',
        engine: engine,
      );
      await s.ingest(
        externalId: 'out1',
        sender: '+919845012345',
        body: 'Hello there',
        receivedAt: 1798203600000,
        direction: 'out',
        read: true,
        engine: engine,
      );
      await s.ingest(
        externalId: 'hide1',
        sender: 'AD-SPAM',
        body: 'Hidden message',
        receivedAt: 1798207200000,
        engine: engine,
      );
      final int hiddenId = ((await s.messages()).firstWhere(
          (Map<String, Object?> r) => r['external_id'] == 'hide1'))['id'] as int;
      await s.setStarred(hiddenId, true);
      // Hide it the same way the inbox does.
      await s.db.update('messages', <String, Object?>{'deleted': 1},
          where: 'id = ?', whereArgs: <Object?>[hiddenId]);
      final List<ExportedSms> out = await s.exportMessages();
      expect(out, hasLength(2));
      expect(out[0].sender, 'VM-HDFCBK');
      expect(out[0].sim, 'SIM 2');
      expect(out[0].read, isTrue);
      expect(out[1].direction, 'out');
      expect(out.any((ExportedSms m) => m.body == 'Hidden message'), isFalse);
    });

    test('preview counts new and duplicates; import rebuilds money and codes',
        () async {
      final Store s = await tempStore('import');
      final SmsImportPreview before = await s.previewSmsImport(kSample);
      expect(before.total, 3);
      expect(before.fresh, 3);
      expect(before.duplicates, 0);
      expect(before.inbound, 2);
      expect(before.outbound, 1);

      final SmsImportResult first =
          await s.importMessages(kSample, engine: engine);
      expect(first.imported, 3);
      expect(first.skipped, 0);
      expect(first.transactionsAdded, 1);
      expect(first.codesAdded, 1);
      expect(await s.messageCount(), 3);

      final Map<String, Object?> saved = (await s.messages(mode: 'newest'))
          .firstWhere((Map<String, Object?> r) => r['sender'] == 'VM-HDFCBK' && (r['body'] as String).contains('debited'));
      expect((saved['starred'] as num).toInt(), 1);
      expect((saved['read'] as num).toInt(), 1);
      expect(saved['sim'], 'SIM 1');
      final List<Map<String, Object?>> txs = await s.transactions();
      expect(txs, hasLength(1));
      expect((txs.single['amount'] as num).toDouble(), 250.0);
      expect(txs.single['merchant'], 'Swiggy');
      final int outCount = (await s.messages(mode: 'newest'))
          .where((Map<String, Object?> r) => r['direction'] == 'out')
          .length;
      expect(outCount, 1);

      final SmsImportPreview again = await s.previewSmsImport(kSample);
      expect(again.fresh, 0);
      expect(again.duplicates, 3);
      final SmsImportResult second =
          await s.importMessages(kSample, engine: engine);
      expect(second.imported, 0);
      expect(second.skipped, 3);
      expect(second.transactionsAdded, 0);
      expect(second.codesAdded, 0);
      expect(await s.messageCount(), 3);
    });

    test('export -> import round-trips through a second database', () async {
      final Store a = await tempStore('roundA');
      await a.ingest(
        externalId: 'x1',
        sender: 'VM-HDFCBK',
        body: 'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
        receivedAt: 1798200000000,
        read: true,
        sim: 'SIM 2',
        engine: engine,
      );
      await a.ingest(
        externalId: 'x2',
        sender: '+919845012345',
        body: 'Sent message with, comma and "quotes"',
        receivedAt: 1798203600000,
        direction: 'out',
        read: true,
        engine: engine,
      );
      final String json = encodeSmsJson(await a.exportMessages());
      final String csv = encodeSmsCsv(await a.exportMessages());

      for (final String text in <String>[json, csv]) {
        final Store b = await tempStore('roundB');
        final SmsImportBundle bundle = parseSmsImport(text);
        final SmsImportResult result =
            await b.importMessages(bundle.messages, engine: engine);
        expect(result.imported, 2);
        expect(await b.messageCount(), 2);
        final List<Map<String, Object?>> rows = await b.messages(mode: 'newest');
        expect(rows.map((Map<String, Object?> r) => r['body']).toSet(),
            <String>{
              'Rs 100 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
              'Sent message with, comma and "quotes"',
            });
        expect(rows.firstWhere((Map<String, Object?> r) => r['direction'] == 'out')['sender'],
            '+919845012345');
        expect(await b.transactions(), hasLength(1));
      }
    });

    test('duplicate existing content is previewed as duplicate', () async {
      final Store s = await tempStore('dedupe');
      await s.ingest(
        externalId: 'sms_real_1',
        sender: kSample[0].sender,
        body: kSample[0].body,
        receivedAt: kSample[0].receivedAt,
        read: true,
        engine: engine,
      );
      final SmsImportPreview p = await s.previewSmsImport(kSample);
      expect(p.fresh, 2);
      expect(p.duplicates, 1);
    });
  });

  group('screen', () {
    Future<AppState> seededState(Store s) async {
      await s.ingest(
        externalId: 'seed1',
        sender: 'VM-HDFCBK',
        body: 'Rs 50 debited from A/c XX1234 at SWIGGY. Avl Bal: Rs 5,000.',
        receivedAt: 1798100000000,
        engine: engine,
      );
      final AppState state = AppState(store: s, engine: engine);
      state.phase = AppPhase.ready;
      await state.refreshCounts();
      return state;
    }

    Future<void> settle(WidgetTester tester, {int frames = 6}) async {
      for (int i = 0; i < frames; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 80));
      }
    }

    Widget harness(Widget child) => MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: themeFor(Skin.darkSkin),
          home: SkinScope(skin: Skin.darkSkin, child: Aurora(child: child)),
        );

    List<String> texts(WidgetTester tester) => tester
        .widgetList<Text>(find.byType(Text))
        .map((Text t) => t.data ?? '')
        .where((String s) => s.isNotEmpty)
        .toList();

    testWidgets('export writes JSON, import previews then imports', (tester) async {
      final (Store s, AppState state) = (await tester.runAsync(() async {
        final Store st = await tempStore('screen');
        return (st, await seededState(st));
      }))!;
      addTearDown(state.dispose);
      String? savedName;
      Uint8List? savedBytes;
      final List<ExportedSms> incoming = <ExportedSms>[
        kSample[0].copyWithTime(1798300000000),
        kSample[1].copyWithTime(1798303600000),
      ];
      final Uint8List importBytes =
          Uint8List.fromList(utf8.encode(encodeSmsJson(incoming)));

      await tester.pumpWidget(harness(MessagesExportScreen(
        state: state,
        writer: (String name, Uint8List bytes) async {
          savedName = name;
          savedBytes = bytes;
          return name;
        },
        reader: () async => (name: 'my-sms.json', bytes: importBytes),
      )));
      await settle(tester);
      expect(texts(tester).any((String t) => t.contains('1 message')), isTrue);

      await tester.tap(find.text('Export as JSON (restorable)'));
      await settle(tester);
      expect(savedName, contains('smsgrid-messages-'));
      expect(savedName, endsWith('.json'));
      expect(utf8.decode(savedBytes!), contains('VM-HDFCBK'));
      expect(texts(tester).any((String t) => t.startsWith('Saved ')), isTrue);

      await tester.tap(find.text('Import messages from a file'));
      await settle(tester);
      final List<String> preview = texts(tester);
      expect(preview, contains('Ready to import'));
      expect(preview.any((String t) => t.contains('my-sms.json')), isTrue);
      expect(preview, contains('2'));

      final Finder importBtn = find.textContaining('Import 2 messages');
      await tester.ensureVisible(importBtn);
      await tester.pump();
      await tester.tap(importBtn);
      await settle(tester, frames: 10);
      // The post-import refresh (alarms, widget, counts) is real async work;
      // wait for the success line instead of assuming a fixed number of frames.
      for (int i = 0;
          i < 25 &&
              !texts(tester).any((String t) => t.contains('Imported 2 messages'));
          i++) {
        await settle(tester, frames: 2);
      }
      expect(await tester.runAsync(() => s.messageCount()), 3);
      final List<String> after = texts(tester);
      expect(after.any((String t) => t.contains('Imported 2 messages')), isTrue);
      expect(after.any((String t) => t.contains('rebuilt 1 transaction')), isTrue);
    });

    testWidgets('transactions CSV shows the clear refusal', (tester) async {
      final (Store s, AppState state) = (await tester.runAsync(() async {
        final Store st = await tempStore('screen_bad');
        return (st, await seededState(st));
      }))!;
      addTearDown(state.dispose);
      const String tx = 'date,direction,kind,amount,currency,merchant,category,account,bank,instrument,balance,available_limit,due_amount,cash_flow,source\n';
      await tester.pumpWidget(harness(MessagesExportScreen(
        state: state,
        writer: (String n, Uint8List b) async => n,
        reader: () async =>
            (name: 'transactions.csv', bytes: Uint8List.fromList(utf8.encode(tx))),
      )));
      await settle(tester);
      await tester.tap(find.text('Import messages from a file'));
      await settle(tester);
      expect(
        texts(tester).any((String t) => t.contains('transactions CSV')),
        isTrue,
      );
      expect(await tester.runAsync(() => s.messageCount()), 1);
    });

    testWidgets('missing picker reports honestly', (tester) async {
      final (Store s, AppState state) = (await tester.runAsync(() async {
        final Store st = await tempStore('screen_missing');
        return (st, await seededState(st));
      }))!;
      addTearDown(state.dispose);
      await tester.pumpWidget(harness(MessagesExportScreen(state: state)));
      await settle(tester);
      await tester.tap(find.text('Export as CSV (spreadsheet)'));
      await settle(tester);
      expect(texts(tester).any((String t) => t.contains('does not have')), isTrue);
    });
  });
}

extension on ExportedSms {
  ExportedSms copyWithTime(int at) => ExportedSms(
        sender: sender,
        body: body,
        receivedAt: at,
        direction: direction,
        read: read,
        starred: starred,
        sim: sim,
        category: category,
      );
}
