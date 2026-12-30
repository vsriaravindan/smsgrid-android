/// Tests for the 1.28 feature pass: schema v21 conversation flags, parcel
/// details, scheduled SMS, quick replies, offers, reminder bodies, cleanup and
/// automatic backup state.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/investments.dart';
import 'package:smsgrid/src/core/cards.dart';
import 'package:smsgrid/src/core/offers.dart';
import 'package:smsgrid/src/core/reminder_body.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/sms_bridge.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/compose_screen.dart';
import 'package:smsgrid/src/ui/format.dart' as fmt;

late RulesEngine engine;

Future<Store> freshStore() async {
  final Directory dir = await Directory.systemTemp.createTemp('smsgrid_v21');
  addTearDown(() => dir.delete(recursive: true));
  final Store store = await Store.open(path: '${dir.path}/db.sqlite');
  addTearDown(store.close);
  return store;
}

Future<int> addMsg(
  Store store,
  String body, {
  String sender = 'VM-HDFCBK',
  int? at,
  String? id,
  bool read = false,
}) async {
  await store.ingest(
    externalId: id ?? 'test_${body.hashCode}_${at ?? 0}',
    sender: sender,
    body: body,
    receivedAt: at ?? DateTime.now().millisecondsSinceEpoch,
    read: read,
    engine: engine,
  );
  final List<Map<String, Object?>> rows = await store.messages(limit: 500);
  return ((rows.firstWhere((Map<String, Object?> r) => r['body'] == body)['id'])! as num)
      .toInt();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(
      File('assets/rules.json').readAsStringSync(),
    );
  });

  group('conversation pin, rename, hide and filters', () {
    test('pin and custom name survive and appear in pinnedThreads', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await addMsg(store, 'Hello from the bank', at: now, id: 'm1');
      final List<Map<String, Object?>> rows = await store.messages(limit: 5);
      final int threadId = ((rows.first['thread_id'])! as num).toInt();
      await store.setThreadPinned(threadId, true);
      await store.setThreadDisplayName(threadId, 'My Bank');
      final List<Map<String, Object?>> pinned = await store.pinnedThreads();
      expect(pinned, hasLength(1));
      expect(pinned.first['display_name'], 'My Bank');
      expect(pinned.first['unread'], 1);
      await store.setThreadDisplayName(threadId, '   ');
      expect((await store.threadInfo(threadId))!['display_name'], isNull);
      await store.setThreadPinned(threadId, false);
      expect(await store.pinnedThreads(), isEmpty);
    });

    test('hideThread hides every live message and restoreMessages brings them back',
        () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await addMsg(store, 'one', at: now, id: 'm1');
      await addMsg(store, 'two', at: now + 1, id: 'm2');
      final List<Map<String, Object?>> rows = await store.messages(limit: 5);
      final int threadId = ((rows.first['thread_id'])! as num).toInt();
      final List<int> hidden = await store.hideThread(threadId);
      expect(hidden, hasLength(2));
      expect(await store.messageCount(), 0);
      await store.restoreMessages(hidden);
      expect(await store.messageCount(), 2);
    });

    test('unread and blocked filters work through the store', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await addMsg(store, 'read one', at: now, id: 'r1', read: true);
      await addMsg(store, 'unread one', at: now + 1, id: 'u1');
      final List<Map<String, Object?>> unread =
          await store.messages(unread: true, limit: 50);
      expect(unread.map((Map<String, Object?> r) => r['body']), <String>['unread one']);
      expect(await store.messageTotal(unread: true), 1);

      await addMsg(store, 'spammy', sender: 'AD-SPAMMER-P', at: now + 2, id: 's1');
      final List<Map<String, Object?>> before = await store.messages(limit: 50);
      final int spamTid = ((before.firstWhere((Map<String, Object?> r) => r['body'] == 'spammy')['thread_id'])! as num)
          .toInt();
      await store.blockThread(spamTid);
      expect(await store.blockedMessageCount(), 1);
      final List<Map<String, Object?>> blocked =
          await store.messages(blockedOnly: true, limit: 50);
      expect(blocked.map((Map<String, Object?> r) => r['body']), <String>['spammy']);
      expect(
        (await store.messages(limit: 50)).any((Map<String, Object?> r) => r['body'] == 'spammy'),
        isFalse,
      );
    });

    test('markThreadRead and bulk category move update rows', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int id1 = await addMsg(store, 'first', at: now, id: 'a1');
      final int id2 = await addMsg(store, 'second', at: now + 1, id: 'a2');
      final List<Map<String, Object?>> rows = await store.messages(limit: 5);
      final int tid = ((rows.first['thread_id'])! as num).toInt();
      await store.markThreadRead(tid, read: true);
      expect(await store.unreadCount(), 0);
      await store.markThreadRead(tid, read: false);
      expect(await store.unreadCount(), 2);
      await store.setMessagesCategory(<int>[id1, id2], 'order');
      final List<Map<String, Object?>> moved =
          await store.messages(category: 'order', limit: 5);
      expect(moved, hasLength(2));
    });
  });

  group('parcel details', () {
    test('extractDelivery reads item, COD, agent, tracking link and order id', () {
      final Delivery? d = extractDelivery(
        'Delhivery: Your parcel for Item: Wireless Mouse (Order ID ORD-99881) is out for delivery. '
        'COD Rs 1,499. Delivery agent Ramesh can be reached at 9876543210. '
        'Track: https://www.delhivery.com/track/ABC12345678',
        nowMs: DateTime(2026, 12, 30).millisecondsSinceEpoch,
      );
      expect(d, isNotNull);
      expect(d!.courier, 'Delhivery');
      expect(d.itemName, contains('Wireless Mouse'));
      expect(d.codAmount, 1499);
      expect(d.agentPhone, '9876543210');
      expect(d.trackingUrl, contains('delhivery.com/track'));
      expect(d.orderId, 'ORD-99881');
      expect(d.status, 'out_for_delivery');
    });

    test('stored parcel keeps new columns and can be dismissed', () async {
      final Store store = await freshStore();
      await addMsg(
        store,
        'Delhivery: Item: Book. COD Rs 499. Delivery agent: 9123456780. '
        'https://www.delhivery.com/track/ABC12345678 out for delivery',
        sender: 'VM-DELHIVERY',
        id: 'parcel1',
      );
      final List<Map<String, Object?>> rows = await store.deliveries();
      expect(rows, hasLength(1));
      expect(rows.first['item_name'], 'Book');
      expect(rows.first['cod_amount'], 499);
      expect(rows.first['agent_phone'], '9123456780');
      final int id = ((rows.first['id'])! as num).toInt();
      await store.setDeliveryDismissed(id, dismissed: true);
      final List<Map<String, Object?>> after = await store.deliveries();
      expect(after.first['dismissed'], 1);
      await store.setDeliveryDismissed(id, dismissed: false);
      expect((await store.deliveries()).first['dismissed'], 0);
    });
  });

  group('quick replies and scheduled SMS', () {
    test('quick replies default, save and reload', () async {
      final Store store = await freshStore();
      expect(await store.quickReplies(), Store.kDefaultQuickReplies);
      await store.setQuickReplies(<String>['Yes', '  ', 'Call you later']);
      expect(await store.quickReplies(), <String>['Yes', 'Call you later']);
    });

    test('scheduled messages insert, list pending, cancel and update status',
        () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int id = await store.addScheduledSms(
        to: '9876543210',
        body: 'Happy birthday',
        sendAt: now + 60000,
      );
      final List<Map<String, Object?>> pending = await store.scheduledSms();
      expect(pending, hasLength(1));
      expect(pending.first['to_address'], '9876543210');
      await store.updateScheduledSmsStatus(id, 'sent', sentAt: now + 60000);
      expect(await store.scheduledSms(), isEmpty);
      final List<Map<String, Object?>> all =
          await store.scheduledSms(pendingOnly: false);
      expect(all.first['status'], 'sent');
      final int id2 = await store.addScheduledSms(
        to: '9876543210',
        body: 'Later',
        sendAt: now + 120000,
      );
      await store.cancelScheduledSms(id2);
      expect(await store.scheduledSms(pendingOnly: false), hasLength(2));
    });
  });

  group('offers and coupon extraction', () {
    test('extracts code, brand, category and expiry from promo SMS', () {
      final OfferSms? offer = extractOffer(
        messageId: 7,
        sender: 'VM-SWIGGY',
        body: 'Hungry? Use code SAVE50 on Swiggy orders above Rs 299. Valid till 31 Dec 2026. https://swiggy.com/offer',
        receivedAt: DateTime(2026, 12, 30).millisecondsSinceEpoch,
      );
      expect(offer, isNotNull);
      expect(offer!.code, 'SAVE50');
      expect(offer.brand, 'Swiggy');
      expect(offer.category, 'food');
      expect(offer.expiresAt, isNotNull);
      expect(offer.url, contains('swiggy.com'));
    });

    test('does not treat an OTP or a bare number as a coupon code', () {
      final OfferSms? otp = extractOffer(
        messageId: 1,
        sender: 'VM-HDFCBK',
        body: 'Your OTP is 482913 for login. Use code 482913 for verification.',
        receivedAt: DateTime(2026, 12, 30).millisecondsSinceEpoch,
      );
      expect(otp, isNull);
      final OfferSms? noCode = extractOffer(
        messageId: 2,
        sender: 'VM-SALE',
        body: 'Flat 50% off on all orders this weekend!',
        receivedAt: DateTime(2026, 12, 30).millisecondsSinceEpoch,
      );
      expect(noCode, isNull);
    });

    test('store lists promotion and spam messages for the offers scan', () async {
      final Store store = await freshStore();
      await addMsg(store, 'Use code WELCOME100 for 100 off', sender: 'VM-STORE', id: 'o1');
      await addMsg(store, 'Your OTP is 123456', sender: 'VM-HDFCBK', id: 'o2');
      final List<Map<String, Object?>> rows = await store.offerMessages();
      expect(rows, isNotEmpty);
    });
  });

  group('investments and card limits', () {
    test('extractInvestment recognises a SIP alert', () {
      final InvestmentOrder? order = extractInvestment(
        'Your SIP of Rs 5,000 in Axis Bluechip Fund has been debited. '
        'NAV Rs 52.40. 95.420 units allotted.',
        sender: 'VM-AXISMF',
      );
      expect(order, isNotNull);
      expect(order!.kind, 'sip');
      expect(order.amount, 5000);
      expect(order.name, contains('Axis Bluechip'));
      expect(order.units, 95.42);
      expect(order.nav, 52.4);
      expect(order.action, 'buy');
    });

    test('stored investment orders are returned and totalled', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await addMsg(
        store,
        'Your SIP of Rs 2,500 in Nippon India Small Cap Fund has been debited. NAV Rs 120.50. 20.747 units allotted.',
        sender: 'VM-AXISMF',
        at: now,
        id: 'inv1',
      );
      final List<Map<String, Object?>> rows = await store.investmentOrders();
      expect(rows, hasLength(1));
      expect(rows.first['kind'], 'sip');
      expect(rows.first['amount'], 2500);
      expect(await store.investedSince(now - 86400000), 2500);
    });

    test('limitsOf reads total limit and outstanding without confusing available limit',
        () {
      final CardLimits? limits = limitsOf(
        'ICICI Bank Credit Card XX5005 Total Limit: Rs 2,00,000. '
        'Outstanding Amount: Rs 12,345.67. Avl Limit: Rs 1,87,654.33',
      );
      expect(limits, isNotNull);
      expect(limits!.totalLimit, 200000);
      expect(limits.outstanding, closeTo(12345.67, 0.01));
    });

    test('card limits are written on ingest and shown by cardCycles', () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      await addMsg(
        store,
        'ICICI Bank Credit Card XX5005 Total Limit: Rs 2,00,000. '
        'Outstanding Amount: Rs 12,345.67. Avl Limit: Rs 1,87,654.33',
        sender: 'VM-ICICIB',
        at: now,
        id: 'cardlimit1',
      );
      final List<Map<String, Object?>> cycles = await store.cardCycles();
      expect(cycles, hasLength(1));
      expect(cycles.first['total_limit'], 200000);
      expect(cycles.first['card_outstanding'], closeTo(12345.67, 0.01));
    });
  });

  group('reminder body and signature', () {
    test('reminder body includes due, amount, travel seat and notes', () {
      final String body = reminderNotificationBody(
        <String, Object?>{
          'amount': 1250.0,
          'kind': 'bill',
          'notes': 'Pay before 5pm',
          'coach': null,
        },
        dueText: 'Due 31 Dec, 9:00 am',
      );
      expect(body, contains('Due 31 Dec'));
      expect(body, contains('₹1,250'));
      expect(body, contains('Pay before 5pm'));
      final String trip = reminderNotificationBody(
        <String, Object?>{
          'kind': 'travel',
          'coach': 'B5',
          'seat': '11',
          'from_code': 'TJ',
          'to_code': 'MS',
        },
        dueText: 'Departs 29 Dec, 9:50 pm',
      );
      expect(trip, contains('Coach B5'));
      expect(trip, contains('Seat 11'));
      expect(trip, contains('TJ → MS'));
    });

    test('signature appends once and never duplicates', () {
      expect(appendSignature('Hello', ''), 'Hello');
      expect(appendSignature('Hello', '— Sri'), 'Hello\n\n— Sri');
      expect(appendSignature('Hello\n\n— Sri', '— Sri'), 'Hello\n\n— Sri');
    });

    test('24-hour format helper toggles clock labels', () {
      final int at = DateTime(2026, 12, 30, 21, 50).millisecondsSinceEpoch;
      fmt.use24HourFormat = false;
      expect(fmt.clockTime(at), contains('9:50'));
      fmt.use24HourFormat = true;
      expect(fmt.clockTime(at), '21:50');
      fmt.use24HourFormat = false;
    });
  });

  group('cleanup candidates', () {
    test('old OTP, old promotion and blocked candidates are counted separately',
        () async {
      final Store store = await freshStore();
      final int now = DateTime.now().millisecondsSinceEpoch;
      final int old = now - 40 * 86400000;
      await addMsg(
        store,
        '482913 is your OTP for login. Valid for 10 minutes.',
        at: old,
        id: 'otp_old',
      );
      await addMsg(
        store,
        'Mega sale flat 70% off today only',
        sender: 'AD-SHOP-P',
        at: old,
        id: 'promo_old',
      );
      final List<int> otp = await store.oldOtpMessageIds(
        olderThanMs: now - 7 * 86400000,
        nowMs: now,
      );
      expect(otp, hasLength(1));
      final List<int> promo = await store.oldPromotionMessageIds(
        olderThanMs: now - 30 * 86400000,
      );
      expect(promo, isNotEmpty);
    });
  });

  group('automatic backup state', () {
    test('stores passphrase in secure bridge and runs a backup when due',
        () async {
      const MethodChannel channel = MethodChannel('test.smsgrid/sms');
      final Map<String, String> secure = <String, String>{};
      int saved = 0;
      final TestDefaultBinaryMessenger messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
        switch (call.method) {
          case 'secureSet':
            secure['${(call.arguments as Map)['name']}'] =
                '${(call.arguments as Map)['value']}';
            return true;
          case 'secureGet':
            return secure['${(call.arguments as Map)['name']}'];
          case 'secureDelete':
            secure.remove('${(call.arguments as Map)['name']}');
            return null;
          case 'saveAutoBackup':
            saved++;
            return 'Download/SMSGrid/${(call.arguments as Map)['name']}';
          case 'setNotificationPolicy':
          case 'setSuppressedSenders':
          case 'setQuickReplies':
          case 'setNotificationsEnabled':
          case 'scheduleSms':
            return null;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final Store store = await freshStore();
      final AppState state = AppState(
        store: store,
        engine: engine,
        bridge: SmsBridge(channel: channel),
      );
      expect(await state.setAutoBackup(true, passphrase: 'short'), isFalse);
      expect(secure, isEmpty);
      expect(await state.setAutoBackup(true, passphrase: 'correct horse'), isTrue);
      expect(secure['auto_backup_passphrase'], 'correct horse');
      final String? path = await state.runAutoBackupIfDue(force: true);
      expect(path, contains('Download/SMSGrid'));
      expect(saved, 1);
      // A second call inside the interval does nothing new.
      expect(await state.runAutoBackupIfDue(), isNull);
      expect(saved, 1);
      await state.setAutoBackup(false);
      expect(secure, isEmpty);
    });
  });
}
