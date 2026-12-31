/// Renders the real screens at phone and desktop widths and writes PNGs.
///
/// This is the evidence step, not a test: it seeds a real SQLite database from
/// the bundled demo corpus, boots the real widgets, and captures what a user
/// would see. Real TTFs are loaded through [FontLoader] because the test
/// environment's default font draws every glyph as a box, which would make the
/// screenshots useless for judging anything.
///
///   flutter test test/render_screens.dart --update-goldens
///
/// Then open test/goldens/*.png and look at them.
library;

// ignore_for_file: deprecated_member_use

import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sms_plans.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/cards_screen.dart';
import 'package:smsgrid/src/ui/about_screen.dart';
import 'package:smsgrid/src/ui/backup_screen.dart';
import 'package:smsgrid/src/ui/pnr_status.dart';
import 'package:smsgrid/src/ui/cleanup_screen.dart';
import 'package:smsgrid/src/ui/daily_spend_screen.dart';
import 'package:smsgrid/src/ui/investments_screen.dart';
import 'package:smsgrid/src/ui/offers_screen.dart';
import 'package:smsgrid/src/ui/quick_replies_screen.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/compose_screen.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/money_screen.dart';
import 'package:smsgrid/src/ui/reminders_screen.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';
import 'package:smsgrid/src/ui/settings_screen.dart';
import 'package:smsgrid/src/ui/shell.dart';

const Size kPhone = Size(390, 844);
const Size kDesktop = Size(1440, 900);

Future<void> loadFonts() async {
  Future<void> family(String name, List<String> files) async {
    final FontLoader loader = FontLoader(name);
    for (final String file in files) {
      loader.addFont(rootBundle.load(file));
    }
    await loader.load();
  }

  await family('Inter', <String>[
    'assets/fonts/Inter-Regular.ttf',
    'assets/fonts/Inter-Medium.ttf',
    'assets/fonts/Inter-SemiBold.ttf',
    'assets/fonts/Inter-Bold.ttf',
  ]);
  await family('SpaceGrotesk', <String>[
    'assets/fonts/SpaceGrotesk-Medium.ttf',
    'assets/fonts/SpaceGrotesk-Bold.ttf',
  ]);
  await family('JetBrainsMono', <String>[
    'assets/fonts/JetBrainsMono-Regular.ttf',
    'assets/fonts/JetBrainsMono-SemiBold.ttf',
  ]);
  // Without this every Icon renders as an empty box.
  await family('MaterialIcons', <String>['fonts/MaterialIcons-Regular.otf']);
}

/// A populated, believable inbox: the shipped demo corpus plus a handful of
/// messages dated "now", so the code countdown and the due-today tiers are not
/// empty in the screenshots.
Future<AppState> seed() async {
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
      receivedAt: DateTime.tryParse((m['received_at'] ?? '') as String)
              ?.millisecondsSinceEpoch ??
          now,
      read: i % 5 != 0,
      engine: engine,
    );
  }

  // Live OTPs and an arriving parcel, so Codes and Due are not empty.
  final List<Map<String, Object?>> fresh = <Map<String, Object?>>[
    <String, Object?>{
      'sender': 'AD-ICICIB',
      'body': 'Your ICICI Bank Credit Card XX5005 statement for Nov 2026 has been '
          'generated. Total Amount Due is now Rs.60,000.00, minimum due Rs.3,000.00, '
          'due date 25-12-2026.',
      'ago': 604800000,
    },
    <String, Object?>{
      'sender': 'VK-SLICEB',
      'body': 'Your slice credit card bill of Rs 20,000 is due on 18-12-2026.',
      'ago': 500000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank SaveMax Credit Card XX1234 total amount due is Rs.12,500 '
          'on 22-12-2026',
      'ago': 400000000,
    },
    <String, Object?>{
      'sender': 'VK-SLICEB',
      'body': 'Payment of Rs 500 received on your slice credit card. Thank you.',
      'ago': 90000000,
    },
    // Three from one sender in a row: these must fold into one line.
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 250 at BIGBASKET.',
      'ago': 900000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 410 at ZEPTO.',
      'ago': 901000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 99 at SWIGGY.',
      'ago': 902000000,
    },
    <String, Object?>{
      'sender': 'Vm-irmsa-g',
      'body': 'PNR-7006199038\nTrn:22676\nDt:04-12-26 Dep.Time-13:00 Hrs.\n'
          'Frm TJ to TBM\nCls:3A\nP1-B5,11\nBoarding allowed from TJ only\n'
          'Chart Prepared\nUrl for coach position: https://enquiry.indianrail.gov.in/mntes/C?u=ggklkN7xNeifggkNpj',
      'ago': 300000000,
    },
    <String, Object?>{
      'sender': 'Jx-crdsai-s',
      'body': 'Dear Customer, We have received a payment of INR 5223.00 with '
          'Receipt ID pay_U7Id, on 03-Dec-2026 against your Loan A/C no. 13143062 '
          'Credit Saison',
      'ago': 4800000,
    },
    <String, Object?>{
      'sender': 'Jk-icicit-s',
      'body': 'AMAZON PAY IN E COMMERC refund of Rs 799.28 credited to your '
          'ICICI Bank Credit Card XX5005 on 05-DEC-26.',
      'ago': 600000,
    },
    <String, Object?>{
      'sender': 'Ad-icicit-s',
      'body': 'INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26 on '
          'AMAZON PAY IN E. Avl Limit: INR 1,16,125.69.',
      'ago': 1200000,
    },
    <String, Object?>{
      'sender': 'VM-HDFCBK',
      'body': '482913 is your OTP for net banking login. Valid for 10 minutes. '
          'Do not share this code with anyone, including bank staff.',
      'ago': 40000,
    },
    <String, Object?>{
      'sender': 'VM-AMZNIN',
      'body': 'Your Amazon package with OTP 8842 is out for delivery and will be '
          'delivered today by 6 PM.',
      'ago': 900000,
    },
    <String, Object?>{
      'sender': 'VM-SBIINB',
      'body': 'Your SBI credit card bill of Rs 12,480 is due on '
          '${_inDays(2)}. Pay now to avoid late fees.',
      'ago': 5400000,
    },
    <String, Object?>{
      'sender': '+919845012345',
      'body': 'Are we still on for dinner on Saturday? Booked the usual place.',
      'ago': 3600000,
    },
    // Credit-card traffic, so the Cards strip and the card-payment line have
    // something real to show.
    <String, Object?>{
      'sender': 'VM-ICICIB',
      'body': 'Rs.100.00 spent on ICICI Bank Credit Card XX1234 on 07-Dec-26. '
          'Avl Lmt: Rs.99,900.00. To block card call 18001080.',
      'ago': 1800000,
    },
    <String, Object?>{
      'sender': 'AD-IDFCFB',
      'body': 'IDFC FIRST Bank Credit Card XX9999: Rs.1,200 spent at FLIPKART. '
          'Available Limit: Rs.38,800.',
      'ago': 7200000,
    },
    <String, Object?>{
      'sender': 'AD-ICICIB',
      'body': 'Your ICICI Bank Credit Card XX5005 statement for Nov 2026 has been '
          'generated. Total Amount Due is now Rs.60,000.00, minimum due Rs.3,000.00, '
          'due date 25-12-2026.',
      'ago': 604800000,
    },
    <String, Object?>{
      'sender': 'VK-SLICEB',
      'body': 'Your slice credit card bill of Rs 20,000 is due on 18-12-2026.',
      'ago': 500000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank SaveMax Credit Card XX1234 total amount due is Rs.12,500 '
          'on 22-12-2026',
      'ago': 400000000,
    },
    <String, Object?>{
      'sender': 'VK-SLICEB',
      'body': 'Payment of Rs 500 received on your slice credit card. Thank you.',
      'ago': 90000000,
    },
    // Three from one sender in a row: these must fold into one line.
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 250 at BIGBASKET.',
      'ago': 900000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 410 at ZEPTO.',
      'ago': 901000000,
    },
    <String, Object?>{
      'sender': 'AX-RBLBNK',
      'body': 'RBL Bank: Your card XX1234 was used for Rs 99 at SWIGGY.',
      'ago': 902000000,
    },
    <String, Object?>{
      'sender': 'Vm-irmsa-g',
      'body': 'PNR-7006199038\nTrn:22676\nDt:04-12-26 Dep.Time-13:00 Hrs.\n'
          'Frm TJ to TBM\nCls:3A\nP1-B5,11\nBoarding allowed from TJ only\n'
          'Chart Prepared\nUrl for coach position: https://enquiry.indianrail.gov.in/mntes/C?u=ggklkN7xNeifggkNpj',
      'ago': 300000000,
    },
    <String, Object?>{
      'sender': 'Jx-crdsai-s',
      'body': 'Dear Customer, We have received a payment of INR 5223.00 with '
          'Receipt ID pay_U7Id, on 03-Dec-2026 against your Loan A/C no. 13143062 '
          'Credit Saison',
      'ago': 4800000,
    },
    <String, Object?>{
      'sender': 'Jk-icicit-s',
      'body': 'AMAZON PAY IN E COMMERC refund of Rs 799.28 credited to your '
          'ICICI Bank Credit Card XX5005 on 05-DEC-26.',
      'ago': 600000,
    },
    <String, Object?>{
      'sender': 'Ad-icicit-s',
      'body': 'INR 700.00 spent using ICICI Bank Card XX5005 on 09-Dec-26 on '
          'AMAZON PAY IN E. Avl Limit: INR 1,16,125.69.',
      'ago': 1200000,
    },
    <String, Object?>{
      'sender': 'VM-HDFCBK',
      'body': 'ICICI Bank Credit Card XX1234: Payment of Rs.6,000.00 received. '
          'Total Amount Due is now Rs.2,000.00.',
      'ago': 9000000,
    },
  ];
  for (int i = 0; i < fresh.length; i++) {
    final Map<String, Object?> f = fresh[i];
    await store.ingest(
      externalId: 'fresh_$i',
      sender: f['sender']! as String,
      body: f['body']! as String,
      receivedAt: now - (f['ago']! as int),
      read: i != 3,
      engine: engine,
    );
  }

  // Star one message so the pinned tier exists.
  final List<Map<String, Object?>> all = await store.messages(limit: 100);
  if (all.isNotEmpty) {
    await store.setStarred((all[all.length - 2]['id']! as num).toInt(), true);
  }

  final AppState state = AppState(store: store, engine: engine);
  state.phase = AppPhase.ready;
  state.localCount = await store.messageCount();
  state.unreadCount = await store.unreadCount();
  state.deviceCount = state.localCount;
  state.synced = true;
  return state;
}

String _inDays(int days) {
  final DateTime d = DateTime.now().add(Duration(days: days));
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  return '${d.day} ${months[d.month - 1]} ${d.year}';
}

Widget wrap(Widget child, Skin skin) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: themeFor(skin),
    home: SkinScope(
      skin: skin,
      child: Aurora(child: child),
    ),
  );
}


Future<AppState> seedWithExtras(WidgetTester tester) async {
  final AppState state = (await tester.runAsync(seed))!;
  final int now = DateTime.now().millisecondsSinceEpoch;
  await tester.runAsync(() async {
    await state.store.ingest(
      externalId: 'extra_offer_1',
      sender: 'VM-SWIGGY',
      body: 'Hungry? Use code SAVE50 on Swiggy orders above Rs 299. '
          'Valid till 31 Dec 2026. https://swiggy.com/offer',
      receivedAt: now - 3600000,
      engine: state.engine,
    );
    await state.store.ingest(
      externalId: 'extra_offer_2',
      sender: 'VM-AXISMF',
      body: 'Your SIP of Rs 5,000 in Axis Bluechip Fund has been debited. '
          'NAV Rs 52.40. 95.420 units allotted.',
      receivedAt: now - 7200000,
      engine: state.engine,
    );
    await state.store.ingest(
      externalId: 'extra_parcel_1',
      sender: 'VM-DELHIVERY',
      body: 'Delhivery: Your parcel for Item: Wireless Mouse (Order ID ORD-99881) '
          'is out for delivery. COD Rs 1,499. Delivery agent Ramesh can be reached '
          'at 9876543210. Track: https://www.delhivery.com/track/ABC12345678',
      receivedAt: now - 1800000,
      engine: state.engine,
    );
  });
  return state;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await loadFonts();
  });

  Future<void> shoot(
    WidgetTester tester,
    String name,
    Size size,
    WidgetBuilder builder, {
    Skin skin = Skin.darkSkin,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(wrap(Builder(builder: builder), skin));

    // Screens load their own data in initState. Those futures are real I/O, and a
    // testWidgets body runs in a fake-async zone where real I/O never completes —
    // pumping alone leaves every screen stuck on its spinner. Handing control back
    // to the real event loop with runAsync lets the queries finish, and the
    // following pump rebuilds with the results.
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 80));
    }

    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/$name.png'),
    );

    // Tear the tree down so periodic timers (the OTP ticker) are cancelled.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('shell at phone width (bottom bar)', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'shell-390', kPhone, (BuildContext _) => AppShell(state: state));
  });

  testWidgets('inbox at phone width', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'inbox-390', kPhone, (BuildContext _) => InboxScreen(state: state));
  });

  testWidgets('inbox at desktop width (rail layout)', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'inbox-1440', kDesktop, (BuildContext _) => AppShell(state: state));
  });

  testWidgets('inbox at desktop width with light theme', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(
      tester,
      'inbox-1440-light',
      kDesktop,
      (BuildContext _) => AppShell(state: state),
      skin: Skin.lightSkin,
    );
  });

  testWidgets('message detail', (WidgetTester tester) async {
    // Note: every store call in a testWidgets body has to happen inside
    // runAsync — the fake-async zone never completes a real I/O future, so an
    // unwrapped query hangs the test rather than failing it.
    final (AppState state, Map<String, Object?> txn) = (await tester.runAsync(() async {
      final AppState state = await seed();
      final List<Map<String, Object?>> rows =
          await state.store.messages(limit: 40);
      final Map<String, Object?> txn = rows.firstWhere(
        (Map<String, Object?> r) => (r['txn_amount'] as num?) != null,
        orElse: () => rows.first,
      );
      return (state, txn);
    }))!;
    await shoot(
      tester,
      'detail-390',
      kPhone,
      (BuildContext _) => MessageDetailScreen(state: state, message: txn),
    );
  });

  testWidgets('compose', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(
      tester,
      'compose-390',
      kPhone,
      (BuildContext _) => ComposeScreen(
        state: state,
        initialTo: '+91 98450 12345',
        initialBody: 'Running late, reach in 15 minutes.',
      ),
    );
  });

  testWidgets('inbox grouped visible', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
        wrap(Builder(builder: (_) => InboxScreen(state: state)), Skin.darkSkin));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 700));
    });
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(InboxScreen),
      matchesGoldenFile('goldens/inbox-grouped-tall.png'),
    );
  });

  testWidgets('inbox grouped', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    tester.view.physicalSize = kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
        wrap(Builder(builder: (_) => AppShell(state: state)), Skin.darkSkin));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 700));
    });
    await tester.pumpAndSettle();
    // Scroll to the run of RBL messages, where grouping happens.
    final Finder scroller = find.byType(ListView).first;
    await tester.drag(scroller, const Offset(0, -1500));
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(AppShell),
      matchesGoldenFile('goldens/inbox-grouped-390.png'),
    );
  });

  testWidgets('inbox selection', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    tester.view.physicalSize = kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(Builder(builder: (_) => AppShell(state: state)),
        Skin.darkSkin));
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 700));
    });
    await tester.pumpAndSettle();

    // Long-press a row to enter selection mode, which is the only way the bar
    // appears — and the only way to see whether six actions fit at 390px.
    // Long-pressing the sender name lands on the row's InkWell, which is the
    // gesture that enters selection mode.
    final Finder row = find.text('HDFCBK').first;
    await tester.longPress(row);
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(AppShell),
      matchesGoldenFile('goldens/inbox-selection-390.png'),
    );
  });

  testWidgets('cards', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'cards-390', kPhone,
        (BuildContext _) => CardsScreen(state: state));
  });

  testWidgets('money hidden', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await tester.runAsync(state.toggleHideNumbers);
    await shoot(tester, 'money-hidden-390', kPhone,
        (BuildContext _) => MoneyScreen(state: state));
  });

  testWidgets('money', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'money-390', kPhone, (BuildContext _) => MoneyScreen(state: state));
  });

  testWidgets('reminders', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'due-390', kPhone, (BuildContext _) => RemindersScreen(state: state));
  });

  // The conversation view: the answer to "show me the older messages from this
  // sender" has to be visible, not just asserted.
  testWidgets('a sender conversation', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    final List<Map<String, Object?>>? rows = await tester.runAsync(
      () => state.store.messages(limit: 60),
    );
    String address = '';
    if (rows != null) {
      final Map<String, int> counts = <String, int>{};
      for (final Map<String, Object?> row in rows) {
        final String sender = '${row['sender'] ?? ''}';
        counts[sender] = (counts[sender] ?? 0) + 1;
      }
      final List<MapEntry<String, int>> ranked = counts.entries.toList()
        ..sort((MapEntry<String, int> a, MapEntry<String, int> b) =>
            b.value.compareTo(a.value));
      if (ranked.isNotEmpty) address = ranked.first.key;
    }
    if (address.isEmpty) return;
    await shoot(tester, 'sender-thread-390', kPhone,
        (BuildContext _) => SenderThreadScreen(state: state, address: address));
  });

  testWidgets('the chart history screen', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'daily-spend-390', kPhone,
        (BuildContext _) => DailySpendScreen(state: state));
  });

  testWidgets('a card detail page', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    final List<Map<String, Object?>>? cycles =
        await tester.runAsync(() => state.store.cardCycles());
    if (cycles == null || cycles.isEmpty) return;
    await shoot(tester, 'card-detail-390', kPhone,
        (BuildContext _) => CardDetailScreen(state: state, row: cycles.first));
  });

  testWidgets('settings', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    _pretendDeviceReport(state);
    await shoot(tester, 'settings-390', kPhone, (BuildContext _) => SettingsScreen(state: state));
  });

  testWidgets('settings at desktop width', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    _pretendDeviceReport(state);
    await shoot(tester, 'settings-1440', kDesktop,
        (BuildContext _) => AppShell(state: state, initialIndex: 3));
  });

  // The one state the owner keeps reporting: every requirement met, the role
  // prompt opened, the default unchanged. A screenshot of that is the only way to
  // see the diagnostic card without the phone it is describing.
  testWidgets('settings with a failing requirement', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    _pretendDeviceReport(state, hasWapPushReceiver: false);
    // Taller than a phone: the checklist it is meant to show sits below the
    // fold at 844, and a screenshot of the top half proves nothing about it.
    await shoot(tester, 'settings-role-broken-tall', const Size(390, 1180),
        (BuildContext _) => SettingsScreen(state: state));
  });

  testWidgets('offers and coupon codes', (WidgetTester tester) async {
    final AppState state = await seedWithExtras(tester);
    await shoot(tester, 'offers-390', kPhone,
        (BuildContext _) => OffersScreen(state: state));
  });

  testWidgets('investments', (WidgetTester tester) async {
    final AppState state = await seedWithExtras(tester);
    await shoot(tester, 'investments-390', kPhone,
        (BuildContext _) => InvestmentsScreen(state: state));
  });

  testWidgets('quick replies manager', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'quick-replies-390', kPhone,
        (BuildContext _) => QuickRepliesScreen(state: state));
  });

  testWidgets('storage and cleanup', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'cleanup-390', kPhone,
        (BuildContext _) => CleanupScreen(state: state));
  });

  testWidgets('backup screen', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    await shoot(tester, 'backup-390', kPhone,
        (BuildContext _) => BackupScreen(state: state));
  });

  testWidgets('about and privacy', (WidgetTester tester) async {
    await tester.runAsync(seed);
    await shoot(tester, 'about-390', kPhone,
        (BuildContext _) => const AboutScreen());
  });

  testWidgets('settings full list at tall phone', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    _pretendDeviceReport(state);
    await shoot(tester, 'settings-full-tall', const Size(390, 2300),
        (BuildContext _) => SettingsScreen(state: state));
  });

  testWidgets('inbox trip card with PNR Status and chart update', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    final DateTime d = DateTime.now().add(const Duration(days: 2));
    String two(int v) => v.toString().padLeft(2, '0');
    final String date = '${two(d.day)}-${two(d.month)}-${d.year}';
    final int now = DateTime.now().millisecondsSinceEpoch;
    await tester.runAsync(() async {
      await state.store.ingest(
        externalId: 'pnr_wl_shot',
        sender: 'VM-IRCTC',
        body: 'PNR 1013097149\nTrain : 16866 UZHAVAN EXPRESS\n'
            'Journey Dt : $date 21:50\nBoardingStn : TJ\nReservedUpTo : MS\n'
            'CLASS : SL\nP1 : Booking Status : GNWL/65/GN ; '
            'Current Status : GNWL/65/GN\nChartStatus : Chart Not Prepared\n'
            'Remark: CHART NOT DONE',
        receivedAt: now - 60000,
        read: true,
        engine: state.engine,
      );
    });
    await shoot(tester, 'inbox-pnr-wl-390', kPhone,
        (BuildContext _) => InboxScreen(state: state));
    await tester.runAsync(() async {
      await state.store.ingest(
        externalId: 'pnr_chart_shot',
        sender: 'VM-IRCTC',
        body: 'PNR 1013097149\nTrain : 16866 UZHAVAN EXPRESS\n'
            'Journey Dt : $date 21:50\nBoardingStn : TJ\nReservedUpTo : MS\n'
            'CLASS : SL\nP1 : Booking Status : GNWL/65/GN ; '
            'Current Status : CNF/S5/47/SL\nChartStatus : Chart Prepared\n'
            'Remark: CUR BKG ENABLED',
        receivedAt: now - 30000,
        read: true,
        engine: state.engine,
      );
    });
    await shoot(tester, 'inbox-pnr-chart-390', kPhone,
        (BuildContext _) => InboxScreen(state: state));
  });

  Future<void> shootDialog(
    WidgetTester tester,
    String name,
    SmsPlanAdvice advice,
  ) async {
    tester.view.physicalSize = kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(
      Builder(
        builder: (BuildContext context) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            showDialog<PnrStatusConfirmResult>(
              context: context,
              builder: (BuildContext ctx) => PnrStatusConfirmDialog(advice: advice),
            );
          });
          return const Scaffold(body: SizedBox.expand());
        },
      ),
      Skin.darkSkin,
    ));
    await tester.pump();
    await tester.pumpAndSettle();
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/$name.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  }

  testWidgets('PNR confirm dialog with a free-SMS Jio plan', (
    WidgetTester tester,
  ) async {
    await shootDialog(
      tester,
      'pnr-confirm-free-390',
      const SmsPlanAdvice(
        provider: 'Jio',
        planLabel: 'Jio ₹3599 · 365 days · 2.5 GB/day',
        freeSms: true,
        smsPerDay: 100,
        evidence: SmsPlanEvidence.recharge,
        planConfirmed: true,
      ),
    );
  });

  testWidgets('PNR confirm dialog with standard SMS charges', (
    WidgetTester tester,
  ) async {
    await shootDialog(tester, 'pnr-confirm-paid-390', const SmsPlanAdvice.unknown());
  });

  testWidgets('tracker trip card with PNR Status', (WidgetTester tester) async {
    final AppState state = (await tester.runAsync(seed))!;
    final DateTime d = DateTime.now().add(const Duration(days: 2));
    String two(int v) => v.toString().padLeft(2, '0');
    final String date = '${two(d.day)}-${two(d.month)}-${d.year}';
    final int now = DateTime.now().millisecondsSinceEpoch;
    await tester.runAsync(() async {
      await state.store.ingest(
        externalId: 'pnr_wl_tracker_shot',
        sender: 'VM-IRCTC',
        body: 'PNR 1013097149\nTrain : 16866 UZHAVAN EXPRESS\n'
            'Journey Dt : $date 21:50\nBoardingStn : TJ\nReservedUpTo : MS\n'
            'CLASS : SL\nP1 : Booking Status : GNWL/65/GN ; '
            'Current Status : GNWL/65/GN\nChartStatus : Chart Not Prepared\n'
            'Remark: CHART NOT DONE',
        receivedAt: now - 60000,
        read: true,
        engine: state.engine,
      );
    });
    tester.view.physicalSize = kPhone;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(wrap(
      Builder(builder: (BuildContext _) => RemindersScreen(state: state)),
      Skin.darkSkin,
    ));
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 80));
    }
    await tester.tap(find.text('Trips'));
    await tester.pump(const Duration(milliseconds: 100));
    await expectLater(
      find.byType(MaterialApp),
      matchesGoldenFile('goldens/tracker-pnr-390.png'),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 50));
  });
}

/// A device report shaped like a real phone, for the settings screenshots.
///
/// Every field here is what `SmsRoles.report()` returns on a phone that meets the
/// requirements: the demo database cannot answer the PackageManager, so without
/// this the diagnostic card renders as nothing and the screenshot proves nothing.
void _pretendDeviceReport(AppState state, {bool hasWapPushReceiver = true}) {
  state.roleReport = <String, Object?>{
    'sdk': 34,
    'package': 'app.smsgrid.smsgrid',
    'isDefault': false,
    'currentDefaultSms': 'com.samsung.android.messaging',
    'roleAvailable': true,
    'roleHeld': false,
    'hasSendToActivity': true,
    'hasDeliverReceiver': true,
    'hasWapPushReceiver': hasWapPushReceiver,
    'hasRespondService': true,
    'hasReadSms': true,
    'roleRequestResolves': true,
    'roleRequestResolver': 'com.google.android.permissioncontroller',
  };
  state.currentDefaultSms = 'com.samsung.android.messaging';
  state.lastRoleOutcome = 'role_prompt';
}
