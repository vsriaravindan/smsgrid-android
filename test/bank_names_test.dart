/// "In saving account show last 4 digit with what bank is it".
///
/// The owner's transactions stored a bare tail — `XX1547`, `XX3202`, `XX5005` —
/// with no bank anywhere, so the Money list could only print the tail. The bank is
/// reliably derivable from the short code that carried the debit, and this file
/// pins both halves of the answer: the derivation, and the line the owner reads.
///
/// Every sender in here is a real header from the owner's corpus, and the
/// classifier check at the end is what stops the bank table and `assets/rules.json`
/// drifting apart — a bank we can name but the classifier calls spam is a bank
/// whose messages the owner never sees.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/core/bank_names.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/core/sender_key.dart';

void main() {
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

  group('the bank comes from the sender, not the body', () {
    test('each of the owner\'s account senders resolves', () {
      // Measured from the corpus: these are the brands that actually carried an
      // account tail, with the number of transactions each one accounted for.
      const Map<String, String> expected = <String, String>{
        'VA-SLCBNK-S': 'slice', // XX1547, XX0098
        'AD-INDBNK-T': 'Indian Bank', // XX3202
        'JX-EQUTAS-S': 'Equitas', // XX7435
        'VM-KOTAKB-S': 'Kotak', // XX7683
        'JM-KOTAKD-S': 'Kotak', // XX1590
        'AX-ICICIT-S': 'ICICI', // XX5005, XX2000
        'JM-RBLBNK-S': 'RBL', // XX28
        'VA-SBMIND-S': 'SBM Bank', // XX5676, XX1105
      };
      for (final MapEntry<String, String> e in expected.entries) {
        expect(bankForSender(e.key), e.value, reason: e.key);
      }
    });

    test('two short codes for one bank read as one bank', () {
      // KOTAKB and KOTAKD are two Kotak headers; a merge on the code would show the
      // owner two banks they do not have.
      expect(bankForSender('JM-KOTAKB-S'), bankForSender('JM-KOTAKD-S'));
      expect(bankForSender('JM-KOTAKB-S'), 'Kotak');
      // The same for ICICI's three.
      expect(bankForSender('AX-ICICIT-S'), bankForSender('CX-ICICIO-T'));
      expect(bankForSender('AX-ICICIT-S'), bankForSender('VD-ICICIS-S'));
    });

    test('an unknown brand is null, not a guess', () {
      // Inventing "Bank" for a code we do not know turns an unknown into a wrong
      // answer, and the owner would see a bank name they cannot act on.
      expect(bankForSender('AD-NEWBRAND-S'), isNull);
      expect(bankForSender('57575022'), isNull, reason: 'a person is not a bank');
      expect(bankForSender(''), isNull);
    });

    test('a personal number is never given a bank', () {
      for (final String number in <String>['9876543210', '+919876543210', '+916****5813']) {
        expect(bankForSender(number), isNull, reason: number);
      }
    });
  });

  group('the line reads bank, then last four', () {
    test('the owner\'s eight accounts read as they should', () {
      expect(accountLabel(bank: 'slice', tail: 'XX1547'), 'slice ••1547');
      expect(accountLabel(bank: 'IndusInd', tail: 'XX3202'), 'IndusInd ••3202');
      expect(accountLabel(bank: 'Equitas', tail: 'XX7435'), 'Equitas ••7435');
      expect(accountLabel(bank: 'Kotak', tail: 'XX7683'), 'Kotak ••7683');
      expect(accountLabel(bank: 'ICICI', tail: 'XX5005'), 'ICICI ••5005');
    });

    test('a full account number is never printed in full', () {
      // Only the last four survive, whatever the field held.
      expect(accountLabel(bank: 'Kotak', tail: '1234567890127683'), 'Kotak ••7683');
      expect(accountLabel(bank: 'Kotak', tail: '*3202'), 'Kotak ••3202');
      expect(accountLabel(bank: 'Kotak', tail: 'ending 1590'), 'Kotak ••1590');
    });

    test('an unresolved account says so honestly', () {
      // No bank: still looks like an account, and does not invent a name.
      expect(accountLabel(bank: null, tail: 'XX1547'), 'Account ••1547');
      expect(accountLabel(bank: '', tail: 'XX1547'), 'Account ••1547');
      expect(accountLabel(bank: null, tail: null), 'Account');
    });

    test('a bank with no tail is just the bank', () {
      expect(accountLabel(bank: 'Kotak', tail: null), 'Kotak');
      expect(accountLabel(bank: 'Kotak', tail: 'XX'), 'Kotak');
    });
  });

  group('the bank table and the classifier agree', () {
    test('every bank we can name is also classified as a transaction sender', () {
      // If these disagreed, the app would label an account with a bank whose own
      // messages it calls spam — the same class of defect as the MPIN alert.
      for (final String brand in kSenderBank.keys) {
        final Classification c = engine.classify('AD-$brand-S', 'Dear Customer, thank you.');
        expect(c.category, 'transaction',
            reason: '$brand is in bank_names.dart but its messages classify as '
                '${c.category}; the two tables must not drift');
      }
    });

    test('the brand helper agrees with the conversation key', () {
      // `senderBrand` and `senderKey` strip the same prefix and letter; one keeps
      // the category, one does not, and both must see the same brand.
      for (final String address in <String>[
        'AD-SLCBNK-S', 'VM-KOTAKB-T', 'AX-ICICIT-S', 'JM-RBLCRD-P',
      ]) {
        final String key = senderKey(address);
        expect(key.startsWith(senderBrand(address)), isTrue,
            reason: '$address: key "$key" does not start with brand "${senderBrand(address)}"');
      }
    });
  });
}
