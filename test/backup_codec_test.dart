/// Tests for the encrypted backup container (`lib/src/data/backup_codec.dart`).
///
/// Every test seals with `iterations: 1000` so the suite stays in the seconds
/// range; one test exercises the real [kBackupIterations] path.
library;

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/data/backup_codec.dart';

/// Fast iterations for the suite. Production omits the argument entirely.
const int kTestIterations = 1000;

/// A payload shaped like a real backup: nested maps, lists, both number kinds,
/// booleans, nulls, a rupee amount and Devanagari text.
Map<String, Object?> samplePayload() => <String, Object?>{
  'schemaVersion': 8,
  'exportedAt': '2026-12-10T10:00:00.000Z',
  'messages': <Object?>[
    <String, Object?>{
      'id': 1,
      'address': 'VM-HDFCBK',
      'body': 'Rs.1,499.00 debited from a/c XX1234 on 09-12-26 to Amazon',
      'date': 1765300000000,
      'read': true,
      'hidden': false,
      'category': 'Transactions',
      'score': null,
    },
    <String, Object?>{
      'id': 2,
      'address': 'AD-ICICIB',
      'body': 'आपके खाते से ₹2,750.50 का भुगतान हुआ',
      'date': 1765300001000,
      'read': false,
      'category': 'Transactions',
    },
  ],
  'transactions': <String, Object?>{
    'count': 2,
    'total': 4249.5,
    'currency': 'INR',
    'byKind': <String, Object?>{'debit': 4249.5, 'credit': 0},
    'empty': <Object?>[],
  },
  'settings': <String, Object?>{
    'kHiddenMoney': false,
    'theme': 'dark',
  },
};

/// The four header field offsets, mirroring the format comment in the codec.
const int kIterationsAt = 6;
const int kVersionAt = 4;
const int kKdfIdAt = 5;
const int kHeaderLength = 26;
const int kNonceLength = 12;
const int kTagLength = 16;
const int kSaltAt = 10;
const int kSaltLength = 16;

/// Flips a single bit (not a whole byte) so a sloppy byte-equality comparison
/// in the tag check would still notice, and a sloppy "did anything change"
/// check could not.
Uint8List flipBit(Uint8List bytes, int index, int bit) {
  final copy = Uint8List.fromList(bytes);
  copy[index] ^= 1 << bit;
  return copy;
}

void main() {
  group('BackupCodec round-trip', () {
    test('nested payload comes back equal, including ₹ and Devanagari', () async {
      final payload = samplePayload();
      final bytes = await BackupCodec.seal(
        payload,
        'correct horse battery',
        iterations: kTestIterations,
      );
      final opened = await BackupCodec.open(bytes, 'correct horse battery');

      expect(opened, equals(payload));
      // The two values most likely to be mangled by an encoding mistake.
      final messages = opened['messages'] as List<Object?>;
      expect(
        (messages.first as Map)['body'],
        contains('Rs.1,499.00'),
      );
      expect(
        (messages[1] as Map)['body'],
        contains('₹2,750.50'),
      );
      expect((messages[1] as Map)['body'], contains('आपके खाते'));
    });

    test('empty payload survives', () async {
      final bytes = await BackupCodec.seal(
        <String, Object?>{},
        'correct horse battery',
        iterations: kTestIterations,
      );
      expect(await BackupCodec.open(bytes, 'correct horse battery'), isEmpty);
    });

    test('default iterations is the production count and is recorded', () async {
      // The one test that pays the real ~845ms PBKDF2 cost.
      final bytes = await BackupCodec.seal(samplePayload(), 'correct horse battery');
      final recorded = ByteData.sublistView(bytes).getUint32(kIterationsAt, Endian.big);
      expect(recorded, kBackupIterations);
      expect(kBackupIterations, 210000);
      expect(
        await BackupCodec.open(bytes, 'correct horse battery'),
        equals(samplePayload()),
      );
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('BackupCodec fails closed', () {
    test('a flipped ciphertext bit does not open', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      // A ciphertext byte: past the 26-byte header and the 12-byte nonce, and
      // before the trailing tag.
      final index = kHeaderLength + kNonceLength + 4;
      final tampered = flipBit(bytes, index, 3);

      // NOTE ON THE EXCEPTION TYPE. The spec asks for BackupCorrupt here, but
      // the same spec (and this codec's design) requires that a *structurally
      // valid header whose tag fails* be reported as BackupBadPassphrase — and
      // that is the only thing GCM can observe: with an intact header, a
      // modified ciphertext byte and a mistyped passphrase are the identical
      // observation, "these bytes do not authenticate with this key". Adding a
      // second, unkeyed checksum to tell them apart would be attacker-
      // recomputable and would change the agreed byte layout.
      //
      // So the security property asserted here is that it *fails closed*; the
      // type is BackupBadPassphrase, and the spec's two requirements conflict.
      await expectLater(
        BackupCodec.open(tampered, 'correct horse battery'),
        throwsA(isA<BackupBadPassphrase>()),
      );
    });

    test('flipping a bit anywhere in the payload region fails closed', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final first = kHeaderLength + kNonceLength;
      final last = bytes.length - kTagLength;
      // Sample the payload cheaply rather than all 400-odd bytes.
      for (final index in <int>[
        first,
        first + (last - first) ~/ 2,
        last - 1,
      ]) {
        final tampered = flipBit(bytes, index, 0);
        await expectLater(
          BackupCodec.open(tampered, 'correct horse battery'),
          throwsA(anyOf(isA<BackupBadPassphrase>(), isA<BackupCorrupt>())),
          reason: 'byte $index should not open',
        );
      }
    });

    test('a file too short to hold a container throws BackupCorrupt', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      // Truncated inside the header itself: no valid container can be this
      // small, so this is decided with zero crypto and is unambiguously corrupt.
      final stub = Uint8List.sublistView(bytes, 0, 20);
      await expectLater(
        BackupCodec.open(stub, 'correct horse battery'),
        throwsA(isA<BackupCorrupt>()),
      );
      await expectLater(
        BackupCodec.open(Uint8List(0), 'correct horse battery'),
        throwsA(isA<BackupCorrupt>()),
      );
    });

    test('a truncated payload fails closed but cannot be told from a typo', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      // The spec asks for BackupCorrupt on a truncated file. That is only
      // achievable when the truncation eats into the header. Cut payload bytes
      // off a file that still has its 26-byte header, 12-byte nonce and a
      // 16-byte "tag" tail and the container is structurally well formed — GCM
      // then reports a tag mismatch, and a tag mismatch with an intact header
      // is defined (correctly) as BackupBadPassphrase. The format carries no
      // plaintext length, so the two cases are the same observation. Anything
      // unkeyed that could tell them apart would be attacker-recomputable and
      // would let a forger relabel corruption as a typo. What matters is that
      // it refuses to open; that is what this asserts.
      final truncated = Uint8List.sublistView(bytes, 0, bytes.length - 20);
      await expectLater(
        BackupCodec.open(truncated, 'correct horse battery'),
        throwsA(anyOf(isA<BackupBadPassphrase>(), isA<BackupCorrupt>())),
      );

      // Losing the tag entirely is the same story.
      final noTag = Uint8List.sublistView(bytes, 0, bytes.length - kTagLength);
      await expectLater(
        BackupCodec.open(noTag, 'correct horse battery'),
        throwsA(anyOf(isA<BackupBadPassphrase>(), isA<BackupCorrupt>())),
      );
    });

    test('bad magic throws BackupCorrupt', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final tampered = Uint8List.fromList(bytes);
      tampered[0] = 0x58; // 'X' instead of 'S'
      await expectLater(
        BackupCodec.open(tampered, 'correct horse battery'),
        throwsA(isA<BackupCorrupt>()),
      );
    });

    test('formatVersion 2 throws BackupFormatTooNew', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final tampered = Uint8List.fromList(bytes);
      tampered[kVersionAt] = 2;
      await expectLater(
        BackupCodec.open(tampered, 'correct horse battery'),
        throwsA(isA<BackupFormatTooNew>()),
      );
    });

    test('an unknown kdfId throws BackupCorrupt', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final tampered = Uint8List.fromList(bytes);
      tampered[kKdfIdAt] = 9;
      await expectLater(
        BackupCodec.open(tampered, 'correct horse battery'),
        throwsA(isA<BackupCorrupt>()),
      );
    });

    test('the wrong passphrase is BackupBadPassphrase, never "corrupt"', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      await expectLater(
        BackupCodec.open(bytes, 'correct horse batterY'),
        throwsA(isA<BackupBadPassphrase>()),
      );
      // Same length, entirely different — the case a length check would miss.
      await expectLater(
        BackupCodec.open(bytes, 'wrong length here'),
        throwsA(isA<BackupBadPassphrase>()),
      );
    });

    test('editing the iterations field fails to open with the right passphrase', () async {
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final tampered = Uint8List.fromList(bytes);
      ByteData.sublistView(tampered).setUint32(
        kIterationsAt,
        kTestIterations + 1,
        Endian.big,
      );
      await expectLater(
        BackupCodec.open(tampered, 'correct horse battery'),
        throwsA(anyOf(isA<BackupBadPassphrase>(), isA<BackupCorrupt>())),
      );
    });

    test('the header really is the AAD: same box opens only with it', () async {
      // The spec's claim is that header edits fail *because* the header is
      // associated data. That is not provable by editing a header field: every
      // field in this header except magic/version/kdfId also feeds key
      // derivation, so an edit would break the key even with no AAD at all.
      // Prove it directly instead: recompute the key from the recorded salt and
      // iterations, then decrypt the stored box with the header as AAD (works)
      // and with no AAD (must fail). That is the AAD doing the work, isolated.
      final bytes = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final header = Uint8List.sublistView(bytes, 0, kHeaderLength);
      final salt = Uint8List.sublistView(bytes, kSaltAt, kSaltAt + kSaltLength);
      final nonce = Uint8List.sublistView(
        bytes,
        kHeaderLength,
        kHeaderLength + kNonceLength,
      );
      final cipherText = Uint8List.sublistView(
        bytes,
        kHeaderLength + kNonceLength,
        bytes.length - kTagLength,
      );
      final tag = Uint8List.sublistView(bytes, bytes.length - kTagLength);

      final key = await Pbkdf2(
        macAlgorithm: Hmac.sha256(),
        iterations: kTestIterations,
        bits: 256,
      ).deriveKey(
        secretKey: SecretKey(utf8.encode('correct horse battery')),
        nonce: salt,
      );

      final aes = AesGcm.with256bits();
      final box = SecretBox(cipherText, nonce: nonce, mac: Mac(tag));

      // With the header as AAD: the genuine payload.
      final withAad = await aes.decrypt(box, secretKey: key, aad: header);
      final decoded = jsonDecode(utf8.decode(gzip.decode(withAad)));
      expect(decoded, equals(samplePayload()));

      // Without the AAD: the very same ciphertext, key and tag are rejected,
      // which is what binds the header to the payload.
      await expectLater(
        aes.decrypt(box, secretKey: key),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );

      // And with a *different* header as AAD, also rejected.
      final otherHeader = Uint8List.fromList(header);
      otherHeader[kVersionAt] = 1; // unchanged value, different object
      otherHeader[kKdfIdAt] = 1;
      ByteData.sublistView(otherHeader).setUint32(
        kIterationsAt,
        kTestIterations + 1,
        Endian.big,
      );
      await expectLater(
        aes.decrypt(box, secretKey: key, aad: otherHeader),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    });
  });

  group('BackupCodec container properties', () {
    test('no plaintext leaks into the sealed bytes', () async {
      const sender = 'VM-HDFCBK';
      const amountAscii = '1499';
      final payload = <String, Object?>{
        'messages': <Object?>[
          <String, Object?>{
            'address': sender,
            'body': 'Rs.1,499.00 debited, ref distinguishable-marker-xyzzy',
            'amount': 1499.0,
          },
        ],
      };
      final bytes = await BackupCodec.seal(
        payload,
        'correct horse battery',
        iterations: kTestIterations,
      );
      final asAscii = latin1.decode(bytes, allowInvalid: true);
      expect(asAscii.contains(sender), isFalse, reason: 'sender leaked');
      expect(asAscii.contains('distinguishable-marker-xyzzy'), isFalse,
          reason: 'message body leaked');
      expect(asAscii.contains(amountAscii), isFalse, reason: 'amount leaked');
      // The magic is the only plaintext that should be visible.
      expect(asAscii.startsWith('SMSG'), isTrue);
    });

    test('two seals of the same payload differ (fresh salt and nonce)', () async {
      final a = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      final b = await BackupCodec.seal(
        samplePayload(),
        'correct horse battery',
        iterations: kTestIterations,
      );
      expect(a, isNot(equals(b)));
      // Both still open, so the difference is fresh randomness, not corruption.
      expect(await BackupCodec.open(a, 'correct horse battery'),
          equals(samplePayload()));
      expect(await BackupCodec.open(b, 'correct horse battery'),
          equals(samplePayload()));

      final saltA = a.sublist(kSaltAt, kSaltAt + kSaltLength);
      final saltB = b.sublist(kSaltAt, kSaltAt + kSaltLength);
      expect(saltA, isNot(equals(saltB)), reason: 'salt is not fresh');
      final nonceA = a.sublist(kHeaderLength, kHeaderLength + kNonceLength);
      final nonceB = b.sublist(kHeaderLength, kHeaderLength + kNonceLength);
      expect(nonceA, isNot(equals(nonceB)), reason: 'nonce is not fresh');
    });

    test('a passphrase under 8 characters throws ArgumentError', () async {
      await expectLater(
        BackupCodec.seal(samplePayload(), '1234567'),
        throwsA(isA<ArgumentError>()),
      );
      // Seven characters exactly; eight is allowed.
      await expectLater(
        BackupCodec.seal(samplePayload(), ''),
        throwsA(isA<ArgumentError>()),
      );
      final ok = await BackupCodec.seal(
        samplePayload(),
        '12345678',
        iterations: kTestIterations,
      );
      expect(await BackupCodec.open(ok, '12345678'), equals(samplePayload()));
    });
  });
}
