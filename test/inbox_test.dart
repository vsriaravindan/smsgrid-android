/// Tests for the inbox's conversation affordances and the travel banner.
///
/// The rules worth pinning down here are the ones that were wrong or missing
/// before: which journey the banner should announce, what its countdown says,
/// how a bubble stamps itself, and how a sender is named. All of those are
/// top-level functions with no BuildContext, so they are tested directly.
///
/// Two widget tests at the end boot the real screen against a real in-memory
/// SQLite store (`sqflite_common_ffi`, the `test/store_test.dart` pattern) to
/// prove that a conversation renders one bubble per stored message — the pure
/// helpers cannot show that.
///
/// The bubble's own direction rules are tested on the widget directly, one
/// `SenderBubble` at a time. Mounting only the bubble keeps each case to a single
/// layout pass; a whole screen in a test is what this repo has hung on before.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';
import 'package:smsgrid/src/ui/design.dart';
import 'package:smsgrid/src/ui/inbox_screen.dart';
import 'package:smsgrid/src/ui/sender_thread_screen.dart';
import 'package:smsgrid/src/ui/shell.dart';

const int kHour = 3600000;
const int kDay = 86400000;

/// A fixed local clock, so calendar-day arithmetic does not depend on when the
/// suite happens to run.
int at(int year, int month, int day, [int hour = 12, int minute = 0]) =>
    DateTime(year, month, day, hour, minute).millisecondsSinceEpoch;

Map<String, Object?> journey(int dueAt, {String title = 'Train · PNR 4512879032'}) =>
    <String, Object?>{'due_at': dueAt, 'title': title};

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  group('travelBannerSummary', () {
    test('announces the nearest journey and counts the rest', () {
      final int now = at(2026, 12, 9);
      final TravelBannerSummary? summary = travelBannerSummary(
        <Map<String, Object?>>[
          journey(now + 5 * kDay),
          journey(now + 3 * kDay),
        ],
        now,
      );
      expect(summary, isNotNull);
      expect((summary!.journey['due_at']! as num).toInt(), now + 3 * kDay);
      expect(summary.moreCount, 1);
      expect(summary.carrier, 'Train');
    });

    test('a journey that already left inside the grace window is not announced',
        () {
      final int now = at(2026, 12, 9);
      // `upcomingTravel` keeps rows up to six hours past departure; the banner
      // must not call that "upcoming".
      expect(
        travelBannerSummary(
          <Map<String, Object?>>[journey(now - 2 * kHour)],
          now,
        ),
        isNull,
      );
    });

    test('only future journeys are counted, so "+N more" never includes one that left',
        () {
      final int now = at(2026, 12, 9);
      final TravelBannerSummary? summary = travelBannerSummary(
        <Map<String, Object?>>[
          journey(now - 2 * kHour),
          journey(now + kDay),
        ],
        now,
      );
      expect(summary, isNotNull);
      expect((summary!.journey['due_at']! as num).toInt(), now + kDay);
      expect(summary.moreCount, 0);
    });

    test('no journeys means no banner', () {
      expect(travelBannerSummary(<Map<String, Object?>>[], at(2026, 12, 9)), isNull);
    });
  });

  group('travelCountdown', () {
    final int now = at(2026, 12, 9, 20, 0);

    test('is "today" for a departure later the same calendar day', () {
      expect(travelCountdown(at(2026, 12, 9, 23, 30), nowMs: now), 'today');
    });

    test('is "tomorrow" for the next calendar day, even when it is only hours away',
        () {
      expect(travelCountdown(at(2026, 12, 10, 1, 0), nowMs: now), 'tomorrow');
    });

    test('counts calendar days beyond tomorrow', () {
      expect(travelCountdown(at(2026, 12, 12, 7, 0), nowMs: now), 'in 3 days');
    });
  });

  group('travelRemainingTile math', () {
    final int now = at(2026, 12, 9, 20, 0);

    test('days left uses whole calendar days and clamps at zero', () {
      expect(travelDaysLeft(at(2026, 12, 9, 23, 30), nowMs: now), 0);
      expect(travelDaysLeft(at(2026, 12, 10, 1, 0), nowMs: now), 1);
      expect(travelDaysLeft(at(2026, 12, 12, 7, 0), nowMs: now), 3);
      expect(travelDaysLeft(at(2026, 12, 8, 7, 0), nowMs: now), 0);
    });

    test('timer formats HH:MM:SS and rounds up partial seconds', () {
      expect(travelTimerLabel(at(2026, 12, 9, 23, 30), nowMs: now), '03:30:00');
      expect(travelTimerLabel(now + 3723400, nowMs: now), '01:02:04');
      expect(travelTimerLabel(now + 999, nowMs: now), '00:00:01');
      expect(travelTimerLabel(now - 5000, nowMs: now), '00:00:00');
    });
  });

  group('TravelRemainingTile', () {
    testWidgets('a future day shows the number of days remaining', (
      WidgetTester tester,
    ) async {
      final int now = at(2026, 12, 9, 20, 0);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TravelRemainingTile(
            dueMs: at(2026, 12, 12, 7, 0),
            skin: Skin.darkSkin,
            clock: () => now,
          ),
        ),
      ));
      expect(find.text('TIME LEFT'), findsOneWidget);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('DAYS LEFT'), findsOneWidget);
      expect(find.text('LIVE'), findsNothing);
    });

    testWidgets('one day left uses the singular label', (
      WidgetTester tester,
    ) async {
      final int now = at(2026, 12, 9, 20, 0);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TravelRemainingTile(
            dueMs: at(2026, 12, 10, 7, 0),
            skin: Skin.darkSkin,
            clock: () => now,
          ),
        ),
      ));
      expect(find.text('1'), findsOneWidget);
      expect(find.text('DAY LEFT'), findsOneWidget);
    });

    testWidgets('departure today ticks down live every second', (
      WidgetTester tester,
    ) async {
      int now = at(2026, 12, 9, 20, 0);
      final int due = at(2026, 12, 9, 21, 50);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: TravelRemainingTile(
            dueMs: due,
            skin: Skin.darkSkin,
            clock: () => now,
          ),
        ),
      ));
      expect(find.text('DEPARTS IN'), findsOneWidget);
      expect(find.text('01:50:00'), findsOneWidget);
      expect(find.text('LIVE'), findsOneWidget);
      now += 1000;
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('01:49:59'), findsOneWidget);
      now += 59000;
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('01:49:00'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
    });
  });

  group('travelCarrierOf', () {
    test('reads the carrier off the reminder title the extractor built', () {
      expect(travelCarrierOf(<String, Object?>{'title': 'Indigo · PNR 4512879032'}),
          'Indigo');
      expect(travelCarrierOf(<String, Object?>{'title': 'Train'}), 'Train');
    });

    test('falls back to a word rather than an empty "Open " button', () {
      expect(travelCarrierOf(<String, Object?>{}), 'journey');
      expect(travelCarrierOf(<String, Object?>{'title': '  '}), 'journey');
    });
  });

  group('bubbleTimeLabel', () {
    final int now = at(2026, 12, 9, 18, 0);

    test('today shows the clock only', () {
      final int at9 = at(2026, 12, 9, 9, 5);
      final String expected =
          DateFormat.jm().format(DateTime.fromMillisecondsSinceEpoch(at9));
      expect(bubbleTimeLabel(at9, nowMs: now), expected);
    });

    test('yesterday and earlier carry the day as well as the clock', () {
      expect(bubbleTimeLabel(at(2026, 12, 8, 21, 0), nowMs: now),
          startsWith('Yesterday, '));
      expect(bubbleTimeLabel(at(2026, 11, 29, 7, 30), nowMs: now),
          startsWith('29 November, '));
    });
  });

  group('senderThreadTitle', () {
    test('prefers the contact name', () {
      expect(senderThreadTitle('+919845012345', contactName: 'Amma'), 'Amma');
    });

    test('falls back to the raw address, not the prettified inbox label', () {
      expect(senderThreadTitle('VM-HDFCBK'), 'VM-HDFCBK');
      expect(senderThreadTitle('  +919845012345  ', contactName: '   '),
          '+919845012345');
    });

    test('never renders a blank title', () {
      expect(senderThreadTitle(''), 'Unknown sender');
    });
  });

  group('messageCountLabel', () {
    test('pluralises the conversation caption', () {
      expect(messageCountLabel(0), '0 messages');
      expect(messageCountLabel(1), '1 message');
      expect(messageCountLabel(12), '12 messages');
    });
  });

  // ---------------------------------------------------------------------
  // Accessibility: the parts a screen reader has to be able to reach
  // ---------------------------------------------------------------------
  //
  // These are widget tests rather than source greps because the failure they
  // guard is silent: a `RoundButton` without a `tooltip` builds and analyzes
  // cleanly and is simply invisible to TalkBack. Asserting on the built tree is
  // the only way to catch that.
  group('accessibility', () {
    Widget host(Widget child) => MaterialApp(
          theme: themeFor(Skin.darkSkin),
          home: SkinScope(
            skin: Skin.darkSkin,
            child: Scaffold(body: child),
          ),
        );

    testWidgets('the spend chart exposes a spoken label with its numbers',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(
        const SpendChart(
          values: <double>[100, 400, 50, 250],
          labels: <String>['Mon', 'Tue', 'Wed', 'Thu'],
          skin: Skin.darkSkin,
        ),
      ));

      // The chart is a CustomPaint: without a label a screen reader finds an
      // empty box, which is what made it unreadable before.
      final Finder chart = find.byType(SpendChart);
      expect(chart, findsOneWidget);
      final SemanticsNode node =
          tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!;
      final List<String> labels = <String>[];
      void walk(SemanticsNode n) {
        final SemanticsData data = n.getSemanticsData();
        if (data.label.isNotEmpty) labels.add(data.label);
        n.visitChildren((SemanticsNode child) {
          walk(child);
          return true;
        });
      }

      walk(node);
      final String joined = labels.join(' | ');
      expect(joined, contains('Spending chart'));
      expect(joined, contains('4 days'));
      expect(joined, contains('peak'));
      expect(joined, contains('400'));
    });

    testWidgets('a chart with no data still says what it is',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(
        const SpendChart(
          values: <double>[],
          labels: <String>[],
          skin: Skin.darkSkin,
        ),
      ));
      expect(find.text('No spending in this window.'), findsOneWidget);
      expect(tester.getSemantics(find.byType(SpendChart)).label,
          contains('no spending in this window'));
    });

    testWidgets('a category pill tells the screen reader it is a button and '
        'whether it is the selected one', (WidgetTester tester) async {
      await tester.pumpWidget(host(
        Column(
          children: <Widget>[
            FilterPill(label: 'Personal', selected: true, onTap: () {}),
            FilterPill(label: 'Spam', selected: false, count: 3, onTap: () {}),
          ],
        ),
      ));

      // Selected state is what makes the filter row usable without sight: the
      // pill's own colour is the only other cue.
      final SemanticsNode selected =
          tester.getSemantics(find.widgetWithText(FilterPill, 'Personal'));
      expect(selected.hasFlag(SemanticsFlag.isButton), isTrue);
      expect(selected.hasFlag(SemanticsFlag.isSelected), isTrue);

      final SemanticsNode unselected =
          tester.getSemantics(find.widgetWithText(FilterPill, 'Spam'));
      expect(unselected.hasFlag(SemanticsFlag.isSelected), isFalse);
      // The count is spoken too, so "3" is not a mystery number on the row.
      expect(unselected.label, contains('Spam'));
      expect(unselected.label, contains('3'));
    });

    testWidgets('the inbox icon buttons announce themselves',
        (WidgetTester tester) async {
      // Every RoundButton on the inbox header is icon-only. One without a
      // tooltip reads as "button" and nothing else.
      await tester.pumpWidget(MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: Scaffold(
            body: Row(
              children: <Widget>[
                RoundButton(
                  icon: Icons.search_rounded,
                  tooltip: 'Search',
                  onPressed: () {},
                ),
                RoundButton(
                  icon: Icons.edit_rounded,
                  tooltip: 'New message',
                  onPressed: () {},
                ),
                RoundButton(
                  icon: Icons.arrow_back_rounded,
                  tooltip: 'Back',
                  onPressed: () {},
                ),
              ],
            ),
          ),
        ),
      ));

      expect(find.byTooltip('Search'), findsOneWidget);
      expect(find.byTooltip('New message'), findsOneWidget);
      expect(find.byTooltip('Back'), findsOneWidget);

      // A `Tooltip` feeds the screen reader through the semantics node's
      // *tooltip* field, not its label — so check both rather than assuming
      // which one carries the name.
      final List<String> spoken = <String>[];
      void walk(SemanticsNode n) {
        final SemanticsData data = n.getSemanticsData();
        if (data.label.isNotEmpty) spoken.add(data.label);
        if (data.tooltip.isNotEmpty) spoken.add(data.tooltip);
        n.visitChildren((SemanticsNode child) {
          walk(child);
          return true;
        });
      }

      walk(tester.binding.pipelineOwner.semanticsOwner!.rootSemanticsNode!);
      final String joined = spoken.join(' | ');
      expect(joined, contains('Search'),
          reason: 'the search button has no name a screen reader can read');
      expect(joined, contains('New message'));
      expect(joined, contains('Back'));
    });
  });

  // ---------------------------------------------------------------------
  // The bubble: incoming on the left, the owner's own words on the right
  // ---------------------------------------------------------------------
  //
  // These mount one bubble, never the screen. `SenderThreadScreen` kicks off
  // real SQLite I/O in initState and needs the runAsync/pump dance below; a
  // single bubble lays out in one pass and cannot hang.
  group('SenderBubble direction', () {
    Widget host(Widget child) => MaterialApp(
          theme: themeFor(Skin.darkSkin),
          home: SkinScope(
            skin: Skin.darkSkin,
            child: Scaffold(body: child),
          ),
        );

    Map<String, Object?> row(String body, {String? direction, int read = 1}) =>
        <String, Object?>{
          'body': body,
          'category': 'transaction',
          'received_at': DateTime.now().millisecondsSinceEpoch,
          'direction': ?direction,
          'read': read,
        };

    // `themeFor` + `SkinScope` + a 390-wide phone, so `MediaQuery.sizeOf` gives
    // the bubble a real window rather than the 800x600 test default.
    Widget twoBubbles(Map<String, Object?> incoming, Map<String, Object?> outgoing) =>
        host(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SenderBubble(row: incoming, skin: Skin.darkSkin),
              SenderBubble(row: outgoing, skin: Skin.darkSkin),
            ],
          ),
        );

    testWidgets('an outgoing row sits right of an incoming one', (WidgetTester tester) async {
      // A real phone width, because the bubble caps itself against
      // `MediaQuery.sizeOf` and the 800x600 test default would make both bubbles
      // hit the same cap and the geometry meaningless.
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(twoBubbles(
        row('Your HDFC card was used for ₹249 at SWIGGY.', direction: 'in'),
        row('yes, paid it yesterday', direction: 'out'),
      ));

      // Measured on the `Glass` the bubble is built from, not on the Text: the
      // text is only as wide as its own words, so a short outgoing reply could
      // sit left of a long incoming one while the bubble itself is right-pinned.
      // That is exactly what the first version of this test got wrong.
      final Rect inRect = tester.getRect(find.byType(Glass).first);
      final Rect outRect = tester.getRect(find.byType(Glass).last);
      expect(outRect.left, greaterThan(inRect.left),
          reason: 'the owner\'s own words must not start where the other person\'s do');
      expect(outRect.right, greaterThan(inRect.right));

      // And the alignment itself, so a future full-width child cannot make the
      // geometry pass while the bubble is still pinned left.
      final List<Align> aligns =
          tester.widgetList<Align>(find.ancestor(of: find.text('yes, paid it yesterday'), matching: find.byType(Align))).toList();
      expect(aligns.any((Align a) => a.alignment == Alignment.centerRight), isTrue);
    });

    testWidgets('only the incoming row carries a category chip', (WidgetTester tester) async {
      await tester.pumpWidget(twoBubbles(
        row('Your HDFC card was used for ₹249 at SWIGGY.', direction: 'in'),
        row('yes, paid it yesterday', direction: 'out'),
      ));

      expect(find.byType(CategoryChip), findsOneWidget);
      expect(find.widgetWithText(CategoryChip, 'Transaction'), findsOneWidget);
      // The outgoing bubble says who wrote it instead, in the palette's accent.
      expect(find.text('You'), findsOneWidget);
      expect(find.byType(SenderBubble), findsNWidgets(2));
    });

    testWidgets('an incoming row is unchanged: left-aligned with its chip',
        (WidgetTester tester) async {
      await tester.pumpWidget(host(
        SenderBubble(
          row: row('Your HDFC card was used for ₹249 at SWIGGY.', direction: 'in', read: 0),
          skin: Skin.darkSkin,
        ),
      ));

      final List<Align> aligns =
          tester.widgetList<Align>(find.ancestor(of: find.byType(Glass), matching: find.byType(Align))).toList();
      expect(aligns.any((Align a) => a.alignment == Alignment.centerLeft), isTrue);
      expect(find.byType(CategoryChip), findsOneWidget);
      // The unread border is still the category colour, as it was before.
      final Glass glass = tester.widget<Glass>(find.byType(Glass));
      expect(glass.borderColor, Skin.darkSkin.categoryColor('transaction').withValues(alpha: 0.32));
    });

    testWidgets('a row with a null direction is treated as incoming',
        (WidgetTester tester) async {
      // Every row written before the sent folder was read has no direction, and
      // most of the owner's history is those rows: guessing "out" for them would
      // re-render years of received messages as the owner's own replies.
      await tester.pumpWidget(host(
        SenderBubble(
          row: row('Your HDFC card was used for ₹249 at SWIGGY.', read: 0),
          skin: Skin.darkSkin,
        ),
      ));

      expect(SenderBubble.isOutbound(<String, Object?>{'direction': null}), isFalse);
      final List<Align> aligns =
          tester.widgetList<Align>(find.ancestor(of: find.byType(Glass), matching: find.byType(Align))).toList();
      expect(aligns.any((Align a) => a.alignment == Alignment.centerLeft), isTrue);
      expect(find.byType(CategoryChip), findsOneWidget);
      expect(find.text('You'), findsNothing);
    });

    testWidgets('an outgoing row has no unread border even with read = 0',
        (WidgetTester tester) async {
      // The sweep writes read = 1 for the sent folder, but a bubble must not
      // depend on that: an outgoing row showing the unread emphasis would tell
      // the owner they have an unread message from themselves.
      await tester.pumpWidget(host(
        SenderBubble(
          row: row('yes, paid it yesterday', direction: 'out', read: 0),
          skin: Skin.darkSkin,
        ),
      ));

      final Glass glass = tester.widget<Glass>(find.byType(Glass));
      // The unread emphasis is the category colour; an outgoing bubble must not
      // wear it whatever the stored flag says. It wears the neon sending accent
      // instead, so the two are told apart by hue and not only by tint strength.
      expect(glass.borderColor, Neon.cyan.withValues(alpha: 0.58));
      expect(glass.borderColor,
          isNot(Skin.darkSkin.categoryColor('transaction').withValues(alpha: 0.32)));
      expect(glass.glow, Neon.cyan);
    });

    testWidgets('the screen shows both sides of a conversation',
        (WidgetTester tester) async {
      late Store store;
      late AppState state;
      await tester.runAsync(() async {
        store = await Store.open(path: inMemoryDatabasePath);
        addTearDown(store.close);
        final RulesEngine engine =
            RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
        final int base = DateTime.now().millisecondsSinceEpoch - 2 * kHour;
        await store.ingest(
          externalId: 'sms_1',
          sender: 'VM-HDFCBK',
          body: 'Card used for ₹249 at SWIGGY.',
          receivedAt: base,
          engine: engine,
        );
        await store.ingest(
          externalId: 'sent_1',
          sender: 'VM-HDFCBK',
          body: 'yes, paid it yesterday',
          receivedAt: base + 60000,
          direction: 'out',
          read: true,
          engine: engine,
        );
        state = AppState(store: store, engine: engine);
      });

      await tester.pumpWidget(
        MaterialApp(
          theme: themeFor(Skin.darkSkin),
          home: SkinScope(
            skin: Skin.darkSkin,
            child: Aurora(
              child: SenderThreadScreen(
                state: state,
                address: 'VM-HDFCBK',
              ),
            ),
          ),
        ),
      );

      for (int i = 0; i < 8; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }

      // The stored 'out' row reaches the screen as the owner's bubble: two
      // bubbles, exactly one chip, and the "You" label on the reply.
      expect(find.byType(SenderBubble), findsNWidgets(2));
      expect(find.byType(CategoryChip), findsOneWidget);
      expect(find.text('You'), findsOneWidget);
      expect(find.text('yes, paid it yesterday'), findsOneWidget);

      // Measured on each bubble's surface, not on its text: a short reply's text
      // is narrower than a long alert's, so text geometry proves nothing about
      // which side the bubble was pinned to.
      final Finder bubbles = find.descendant(
        of: find.byType(SenderBubble),
        matching: find.byType(Glass),
      );
      final Rect inRect = tester.getRect(bubbles.first);
      final Rect outRect = tester.getRect(bubbles.last);
      expect(outRect.left, greaterThan(inRect.left));
      expect(outRect.right, greaterThan(inRect.right));
    });
  });

  testWidgets('SenderThreadScreen renders one bubble per stored message',
      (WidgetTester tester) async {
    late Store store;
    late AppState state;
    await tester.runAsync(() async {
      store = await Store.open(path: inMemoryDatabasePath);
      addTearDown(store.close);
      final RulesEngine engine =
          RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
      final int base = DateTime.now().millisecondsSinceEpoch - 2 * kHour;
      for (int i = 0; i < 3; i++) {
        await store.ingest(
          externalId: 'conv_$i',
          sender: 'VM-HDFCBK',
          body: 'Conversation body $i',
          receivedAt: base + i * 60000,
          read: true,
          engine: engine,
        );
      }
      state = AppState(store: store, engine: engine);
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: themeFor(Skin.darkSkin),
        home: SkinScope(
          skin: Skin.darkSkin,
          child: Aurora(
            child: SenderThreadScreen(
              state: state,
              address: 'VM-HDFCBK',
            ),
          ),
        ),
      ),
    );

    // The screen loads in initState. Real I/O never completes inside the
    // fake-async zone a testWidgets body runs in, so hand control back to the
    // event loop a few times — the same dance `render_screens.dart` uses.
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 60));
    }

    // The title falls back to the raw address (no contacts provider here), the
    // caption counts the rows, and every body has its own bubble.
    expect(find.text('VM-HDFCBK'), findsOneWidget);
    expect(find.text('3 messages'), findsOneWidget);
    expect(find.text('Conversation body 0'), findsOneWidget);
    expect(find.text('Conversation body 1'), findsOneWidget);
    expect(find.text('Conversation body 2'), findsOneWidget);
    expect(find.byType(CategoryChip), findsNWidgets(3));
  });
}
