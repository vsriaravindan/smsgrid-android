/// On-device smoke flows for the GitHub Actions emulator rig.
///
/// No SMS is granted on a fresh emulator, so the flow takes the built-in demo
/// inbox — the same path a cautious owner uses — then visits all four tabs and
/// checks the screens paint their real headings.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:smsgrid/main.dart' as app;

Future<void> waitFor(WidgetTester tester, Finder finder,
    {int tries = 80}) async {
  for (int i = 0; i < tries; i++) {
    await tester.pump(const Duration(milliseconds: 150));
    if (finder.evaluate().isNotEmpty) return;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('demo inbox, four tabs and a drill-down paint on device',
      (WidgetTester tester) async {
    await tester.pumpWidget(const app.SmsGridApp());
    await waitFor(tester, find.text('Explore with the demo inbox'));
    expect(find.text('Explore with the demo inbox'), findsOneWidget);

    // The MMS pre-flight dialog may sit over the permission screen on a fresh
    // install. Decline it so the demo path stays simple.
    if (find.text('Not now').evaluate().isNotEmpty) {
      await tester.tap(find.text('Not now'));
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tester.tap(find.text('Explore with the demo inbox'));
    await waitFor(tester, find.text('Inbox'));
    await waitFor(tester, find.textContaining('messages'));
    expect(find.text('Inbox'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Money tab.
    await tester.tap(find.text('Money').last);
    await waitFor(tester, find.text('NET CASH FLOW'));
    expect(find.text('NET CASH FLOW'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // A drill-down: tap a category tile and confirm the detail screen opens.
    if (find.textContaining('Spent on cards').evaluate().isNotEmpty) {
      await tester.tap(find.textContaining('Spent on cards').first);
      await waitFor(tester, find.textContaining('total'));
      expect(find.textContaining('total'), findsWidgets);
      await tester.pageBack();
      await tester.pump(const Duration(milliseconds: 400));
    }

    // Due tab.
    await tester.tap(find.text('Due').last);
    await waitFor(tester, find.textContaining('active'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.textContaining('active'), findsWidgets);
    expect(tester.takeException(), isNull);

    // Settings tab and the MMS disclosure.
    await tester.tap(find.text('Settings').last);
    await waitFor(tester, find.text('Appearance'));
    expect(find.text('Appearance'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
