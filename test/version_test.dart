/// The Settings footer must report the build it is running.
///
/// It used to print a hardcoded `SMSGrid 1.1.0` on a `1.6.0` build, and the
/// Settings screen is the one place the owner reads to find out which version
/// they have — so the app lied about itself. The footer now takes its number
/// from the platform (Gradle feeds it `pubspec.yaml`'s `version:`), and these
/// tests fail if that number ever drifts from the manifest again.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/ui/settings_screen.dart';

/// The `version:` line of `pubspec.yaml`, minus the `+build` suffix.
///
/// Read from the file rather than imported, because the point is to catch the
/// pubspec being bumped without the UI following.
String pubspecVersion() {
  final List<String> lines = File('pubspec.yaml').readAsLinesSync();
  final String line = lines.firstWhere(
    (String l) => l.startsWith('version:'),
    orElse: () => throw StateError('pubspec.yaml has no version: line'),
  );
  final String raw = line.substring('version:'.length).trim();
  final int plus = raw.indexOf('+');
  return plus == -1 ? raw : raw.substring(0, plus);
}

void main() {
  group('the footer text', () {
    test('carries the pubspec version', () {
      final String version = pubspecVersion();
      expect(version, matches(RegExp(r'^\d+\.\d+\.\d+$')));

      final String footer = buildVersionFooter(version);
      expect(footer, contains('SMSGrid $version'));
      // The licence survives; the Microsoft reference does not — the owner asked
      // for this app to stop describing itself as a rebuild of someone else's.
      expect(footer, contains('MIT'));
      expect(footer.toLowerCase(), isNot(contains('microsoft')));
      expect(footer, isNot(contains('rebuild')));
    });

    test('drops the number rather than inventing one when unavailable', () {
      final String footer = buildVersionFooter(null);
      expect(footer, startsWith('SMSGrid ·'));
      expect(footer, isNot(matches(RegExp(r'\d+\.\d+\.\d+'))));
    });
  });

  group('the source', () {
    test('has no version literal left in the footer', () {
      final String source = File('lib/src/ui/settings_screen.dart').readAsStringSync();
      // A semver immediately after the product name in a string literal is the
      // exact shape of the bug.
      expect(source, isNot(contains(RegExp(r"'SMSGrid \d+\.\d+\.\d+"))));
      expect(source, contains('buildVersionFooter(_appVersion)'));
    });

    test('credits the author at the end of Settings', () {
      final String source = File('lib/src/ui/settings_screen.dart').readAsStringSync();
      expect(kMadeByLine, 'Made by Sri Aravindan.');
      // It must be drawn, and drawn after the build footer: the owner asked for
      // it at the end of the screen, not buried in a section above.
      final int credit = source.indexOf('kMadeByLine,');
      final int footer = source.indexOf('buildVersionFooter(_appVersion)');
      expect(credit, greaterThan(0), reason: 'the credit line is never drawn');
      expect(footer, greaterThan(0));
      expect(credit, greaterThan(footer),
          reason: 'the credit sits below the build footer, at the end');
    });
  });
}
