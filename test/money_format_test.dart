/// The owner rejected the lakh/crore shorthand: a figure on screen must be the
/// figure in the bank.
///
/// `moneyCompact` printed `₹1L` for ₹1,00,000 and `₹19.4Cr` for a six-month total,
/// and they asked for it fixed — the amount has to read exactly, in Indian
/// grouping. These tests pin that, and pin that the removed helper cannot come
/// back: a formatter that shortens money is the defect, wherever it is called from.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/ui/format.dart';

void main() {
  group('money prints the exact figure', () {
    test('a lakh is written out, not abbreviated', () {
      expect(money(100000), '₹1,00,000');
      expect(money(123456), '₹1,23,456');
      expect(money(250000), '₹2,50,000');
      expect(money(999999), '₹9,99,999');
    });

    test('a crore is written out in Indian grouping', () {
      expect(money(10000000), '₹1,00,00,000');
      expect(money(194146977.43), '₹19,41,46,977.43');
    });

    test('no output contains a lakh or crore suffix', () {
      for (final num v in <num>[
        100000, 123456, 999999, 1000000, 1200000, 5000000, 10000000,
        194146977.43, 15000000, -100000, -1200000,
      ]) {
        final String out = money(v);
        expect(RegExp(r'\d\s*[LlKk]\b|\d\s*[Cc]r\b').hasMatch(out), isFalse,
            reason: 'money($v) printed a compact suffix: $out');
        expect(out, contains('₹'));
      }
    });
  });

  group('the shorthand formatter is gone for good', () {
    /// A file with its comments removed: doc comments that *describe* the old
    /// helper are allowed (and wanted — they record why it went), a live call is
    /// not. Stripping comments first is what tells the two apart.
    String codeOnly(File f) => f
        .readAsLinesSync()
        .where((String l) => !l.trimLeft().startsWith('//'))
        .join('\n');

    test('no source file calls moneyCompact', () {
      final List<File> files = Directory('lib')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.endsWith('.dart'))
          .toList();
      final List<String> offenders = <String>[
        for (final File f in files)
          if (codeOnly(f).contains('moneyCompact(')) f.path,
      ];
      expect(offenders, isEmpty,
          reason: 'moneyCompact is deleted; these still call it: $offenders');
    });

    test('no number is abbreviated with L or Cr anywhere in the UI', () {
      // "₹1L" built by hand out of NumberFormat.compact has the same effect as
      // the deleted helper, so the check is on the code, not the helper name.
      final List<File> files = Directory('lib/src/ui')
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.endsWith('.dart'))
          .toList();
      final List<String> offenders = <String>[
        for (final File f in files)
          if (codeOnly(f).contains('NumberFormat.compact')) f.path,
      ];
      expect(offenders, isEmpty,
          reason: 'compact number formatting is back in: $offenders');
    });
  });
}
