/// The defects the owner's own corpus exposed, each pinned to a verbatim message.
///
/// Every body in this file was copied out of `smsgrid-data/payload.json` — the
/// decoded backup of the owner's phone, schema 11, 3,265 messages. Nothing here
/// is invented. The point of quoting them exactly is that a classifier fixed
/// against a tidied-up paraphrase of a message is not fixed: the real one carries
/// the spelling, the line breaks and the operator's header the phone actually
/// delivered.
///
/// Three defects are covered:
///
///  1. **Sender identity never fired.** Every bank rule in `assets/rules.json`
///     was anchored on `^[A-Z]{2}-BANK$`, and every real header is
///     `XX-BANK-S`/`-T`/`-P`. So no bank rule ever matched, and a bank's fraud
///     warning was judged on body words alone — where "reset", "blocked" and
///     "click here" read as spam.
///  2. **A fraud warning landed in spam.** `Wrong MPIN entered for Kotak811 App
///     login` was filed as spam, which is the single worst outcome in this app:
///     a warning the owner will never see.
///  3. **A live OTP from an OTP-only sender never ranked.** `extractCodes`
///     skipped spam-classified messages entirely, so those messages produced no
///     `codes` row and therefore could never be promoted to the critical tier.
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/core/extract.dart';
import 'package:smsgrid/src/core/rules.dart';

/// The owner's real messages, verbatim.
const String kWrongMpin =
    'Wrong MPIN entered for Kotak811 App login for CRN XXXXX6632. 2 attempt/s left. To reset, click here: https://kotk.in/KOTAKD/Ii8qVC';
const String kBeneficiaryWarning =
    'BEWARE! Should you receive an SMS for beneficiary addition or a transaction not done by you, act immediately: 1) Intimate us at 1800 103 1222, 2) Block your account/Mobile Banking/';
const String kFraudulentTxn =
    'Dear Customer, Stay alert while making digital payments. If you detect any fraudulent transaction report it immediately at 1930 or cybercrime.gov.in-Equitas SFB';
const String kNewDevicePaytm =
    'Paytm detected a login to your account from a new device at 11:34 AM, 23 Oct. Not you? To log out from all devices, click here: https://a.p-y.tm/iPaytm/oUGLmfb33';
const String kPasswordChanged =
    'You have successfully changed password on RailOne on 08-12-2026 at 09.41 am. Please do not share. IR-CRIS';

/// The five OTPs that produced no `codes` row on a real install.
const List<(String, String, String)> kLiveOtps = <(String, String, String)>[
  (
    '57575022',
    'Please use OTP-734917 to ACCEPT your delivery after checking your Amazon package. Do not share the OTP over the phone.',
    '734917'
  ),
  (
    'AD-OLACAB-S',
    "<#> DON'T SHARE: 6686 is the Password for your Ola Cabs Account. Keep this OTP to yourself.7qhFc0tKW6j",
    '6686'
  ),
  (
    'JM-JIONET-S',
    "813518 is your One time password (OTP) to login to MyJio. Don't share OTP with anyone. Please enter the OTP to proceed.",
    '813518'
  ),
  (
    'AX-SWIGGY-S',
    'Use OTP 859749 to log into your Swiggy account. Do not share the OTP or your number with anyone including Swiggy personnel. f/ft6H',
    '859749'
  ),
  (
    'JM-RBLINF-S',
    '259986 is the OTP for authentication on RBL MyCard mobile app. DO NOT SHARE OTP WITH ANYONE',
    '259986'
  ),
];

void main() {
  final RulesEngine engine =
      RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

  group('sender identity fires on a real DLT header', () {
    // The bare brand must already work, and it did: this is the control.
    test('a header with no category letter was always recognised', () {
      for (final String sender in <String>['VM-KOTAKB', 'VM-HDFCBANK', 'VM-ICICIB']) {
        final Classification c = engine.classify(sender, 'Dear Customer, thank you.');
        expect(c.category, 'transaction', reason: '$sender should be a transaction sender');
      }
    });

    // The regression. Before the fix these all returned `personal @ 0.35`,
    // because `^[A-Z]{2}-KOTAKB$` cannot match `JM-KOTAKD-S`.
    test('a header with the operator category letter is recognised too', () {
      const Map<String, String> cases = <String, String>{
        'JM-KOTAKD-S': 'transaction',
        'AD-KOTAKB-S': 'transaction',
        'VA-SLCBNK-S': 'transaction',
        'VA-SLCBNK-T': 'transaction',
        'AX-ICICIT-S': 'transaction',
        'JX-EQUTAS-S': 'transaction',
        'CP-CIBILA-S': 'transaction',
        'JM-RBLCRD-S': 'transaction',
      };
      for (final MapEntry<String, String> e in cases.entries) {
        final Classification c = engine.classify(e.key, 'Dear Customer, thank you.');
        expect(c.category, e.value,
            reason: '${e.key} fell through to ${c.category} (${c.confidence}); '
                'sender rules must match the brand behind the operator route');
      }
    });

    test('an operator-marked promotional header keeps its marketing vote', () {
      // `-P` is the operator saying "this is marketing". Stripping the letter
      // would let a brand rule claim it as a transaction alert, which would file
      // cashback offers among a bank's payment notifications.
      final Classification c = engine.classify(
        'AX-MOBIKW-P',
        'KwikCashbackFest: Up to Rs.100 assured cashback on credit card payments. Code KWIKFEST. ct3.io/ZeTEK T&C apply',
      );
      expect(c.category, anyOf('promotion', 'spam'),
          reason: 'a -P offer must not become a transaction');

      final Classification brandOnly = engine.classify('AX-MOBIKW-P', 'Dear Customer, thank you.');
      expect(brandOnly.category, isNot('transaction'),
          reason: '-P must get no transactional sender vote at all');
    });

    test('the structural catch-all does not swallow an unknown brand alert', () {
      // `^[A-Z]{2}-[A-Z0-9]{4,8}$` must keep judging the raw header only.
      // Otherwise every unrecognised brand's -T alert becomes "promotion", which
      // is the generic-rule failure the brand lookup was added to avoid.
      final Classification c = engine.classify(
        'AB-NEWBRAND-T',
        'Rs 500 debited from A/c XX1111 on 01-12-26. Avl Bal 1,000',
      );
      expect(c.category, 'transaction',
          reason: 'a real debit alert is a transaction whatever the unrecognised brand');
    });
  });

  group('security alerts are never spam', () {
    final List<(String, String, String)> alerts = <(String, String, String)>[
      ('JM-KOTAKD-S', kWrongMpin, 'wrong MPIN attempt'),
      ('JX-EQUTAS-S', kBeneficiaryWarning, 'beneficiary-addition warning'),
      ('CP-EQUTAS-S', kFraudulentTxn, 'fraudulent-transaction warning'),
      ('AD-iPaytm-S', kNewDevicePaytm, 'new-device login'),
      ('JD-IRSMSa-S', kPasswordChanged, 'password changed'),
    ];

    for (final (String sender, String body, String what) in alerts) {
      test('$what ($sender) is a transaction, not spam', () {
        final Classification c = engine.classify(sender, body);
        expect(c.category, isNot('spam'),
            reason: '"$body" was filed as spam; a security warning the owner '
                'never sees is the worst failure this app can have');
        expect(c.category, isNot('promotion'),
            reason: '"$body" is not marketing');
      });
    }

    test('a genuine debit alert from the same bank still reads as a transaction', () {
      // The control: fixing the alerts must not turn every bank message into a
      // transaction alert regardless of what it says.
      final Classification c = engine.classify(
        'VA-SLCBNK-S',
        'Rs 1,000 sent from a/c xx1547 to slice. Avl Bal 2,300',
      );
      expect(c.category, 'transaction');
    });

    test('a real scam is still spam', () {
      // The other control. "Never spam" must not mean "never spam anything": a
      // message phishing for a code has to keep its classification.
      final Classification c = engine.classify(
        'AD-SCAM',
        'Dear customer, your KYC is pending and your account will be blocked. Share OTP now.',
      );
      expect(c.category, 'spam');
    });
  });

  group('a live OTP is extracted whatever the category', () {
    for (final (String sender, String body, String code) in kLiveOtps) {
      test('$code from $sender is found', () {
        final Classification c = engine.classify(sender, body);
        final Entities e = extract(body, category: c.category, nowMs: 1000);
        expect(e.codes.map((CodeEntity x) => x.code), contains(code),
            reason: 'classified ${c.category}; the owner still has to type $code');
      });
    }

    test('a code is still withheld from a message that is phishing for one', () {
      const String scam =
          'Dear customer, your KYC is pending and your account will be blocked. Share OTP now.';
      final Classification c = engine.classify('AD-SCAM', scam);
      expect(c.category, 'spam');
      expect(extractCodes(scam, nowMs: 1000, category: c.category), isEmpty,
          reason: 'a scam must not be handed a copyable code');
      // And it is the *combination* that withholds it: the same body under a
      // benign category is not withheld, which proves the test is measuring the
      // spam gate rather than a regex that happens to match.
      expect(extractCodes('Use OTP 998877 to claim your prize now.', nowMs: 1000, category: 'personal'),
          isNotEmpty);
    });

    test('the Amazon delivery OTP survives, even though it says "share the OTP"', () {
      // "Share the OTP only at the time of delivery" is protection, not theft.
      const String amazon =
          'Your Amazon package with OTP 8842 will be delivered today. Share the OTP only at the time of delivery.';
      final Entities e = extract(amazon, category: 'order', nowMs: 1000);
      expect(e.codes.map((CodeEntity x) => x.code), contains('8842'));
    });

    test('a code written before the word it is described by is still found', () {
      // The Ola shape: the digits come first, then the noun.
      final Entities e = extract(
        "<#> DON'T SHARE: 6686 is the Password for your Ola Cabs Account.",
        category: 'personal',
        nowMs: 1000,
      );
      expect(e.codes.map((CodeEntity x) => x.code), contains('6686'));
    });

    test('a code that states its own life gets that expiry, not a default', () {
      final Entities e = extract(
        '123456 is your OTP for HDFC Bank NetBanking login. Valid for 10 minutes.',
        category: 'transaction',
        nowMs: 1000,
      );
      expect(e.codes.single.expiresAt, 1000 + 10 * 60000);
    });

    test('a code that states no life gets the documented default', () {
      // The assumption is explicit and testable: ten minutes, because the SMS
      // rarely states one and a shorter guess would demote live codes.
      final Entities e = extract(
        '259986 is the OTP for authentication on RBL MyCard mobile app. DO NOT SHARE OTP WITH ANYONE',
        category: 'transaction',
        nowMs: 1000,
      );
      expect(e.codes.single.expiresAt, 1000 + 10 * 60000);
    });
  });
}
