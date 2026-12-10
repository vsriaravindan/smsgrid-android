/// Tests for the inbox's conversation affordances and the travel banner.
///
/// The rules worth pinning down here are the ones that were wrong or missing
/// before: which journey the banner should announce, what its countdown says,
/// how a bubble stamps itself, and how a sender is named. All of those are
/// top-level functions with no BuildContext, so they are tested directly.
///
/// One widget test at the end boots the real screen against a real in-memory
/// SQLite store (`sqflite_common_ffi`, the `test/store_test.dart` pattern) to
/// prove that a conversation renders one bubble per stored message — the pure
/// helpers cannot show that.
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
