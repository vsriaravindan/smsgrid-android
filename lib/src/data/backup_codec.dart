/// The encrypted backup container: a passbook database in, an unreadable file
/// out, and the reverse, failing closed at every step.
///
/// This is deliberately a **pure codec** with no database or Flutter imports.
/// `store.dart` gathers rows into a plain map and hands them here; that split is
/// what lets the whole format be exercised in a unit test on a machine with no
/// phone attached. Nothing in this file knows what a message or a transaction is.
///
/// ## The bytes
///
/// ```
/// magic          4  "SMSG" ASCII
/// formatVersion  1  = 1
/// kdfId          1  = 1   (PBKDF2-HMAC-SHA256)
/// iterations     4  big-endian u32
/// salt          16
/// --- the 26 bytes above are the GCM associated data ---
/// nonce         12
/// ciphertext    ..  AES-256-GCM ciphertext
/// tag           16
/// ```
///
/// The header sits outside the payload but inside the GCM tag, as associated
/// data. That is the entire reason it is laid out this way: an attacker who
/// edits `formatVersion`, swaps the KDF, or drops `iterations` to make brute
/// force cheap changes bytes that the tag covers, so the file simply will not
/// open. Without the AAD those edits would be silently honoured — a file
/// "restorable" at 1000 iterations is a file whose passphrase falls in minutes.
/// Do not encrypt the header or drop it from the AAD to "simplify" this.
///
/// The nonce is *not* in the AAD: GCM already authenticates the IV as part of
/// the tag computation, so it is covered twice over if it were added.
///
/// ## Why [seal] and [open] are `Future`s
///
/// PBKDF2 at 210000 iterations takes ~845 ms on the development machine, and
/// `package:cryptography` implements it asynchronously because it yields to the
/// event loop every few thousand iterations. A synchronous signature would mean
/// either blocking the UI thread for most of a second or reimplementing PBKDF2
/// by hand, and a hand-rolled KDF is exactly the sort of thing that ends up with
/// an off-by-one in the block index. So the API is async and the caller shows
/// its progress state during the await, which is what it has to do anyway.
library;

import 'dart:convert';
import 'dart:io' show gzip;
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Default PBKDF2 iteration count.
///
/// Measured at ~845 ms for 210000 on this machine, which is the most a restore
/// can spend before the owner thinks the app has hung. Do not raise it to a
/// rounder or "more secure" number without timing it again on a real phone —
/// budget Android hardware is several times slower than the development box.
const int kBackupIterations = 210000;

/// Shortest passphrase [BackupCodec.seal] will accept.
///
/// The UI refuses shorter input too, but the codec cannot rely on that: a
/// bypassed check here would let a caller seal a vault behind "1234" forever.
const int kMinPassphraseLength = 8;

/// Container format this build writes and the newest it can read.
const int kBackupFormatVersion = 1;

/// Magic bytes at offset 0: "SMSG".
const List<int> _kMagic = <int>[0x53, 0x4D, 0x53, 0x47];

/// KDF id 1 = PBKDF2-HMAC-SHA256. A future format may add Argon2 as id 2.
const int _kKdfPbkdf2HmacSha256 = 1;

const int _magicLength = 4;
const int _saltLength = 16;
const int _nonceLength = 12;
const int _tagLength = 16;
const int _keyLength = 32; // AES-256

/// Offsets into the container.
const int _versionAt = 4;
const int _kdfIdAt = 5;
const int _iterationsAt = 6;
const int _saltAt = 10;

/// magic + version + kdfId + iterations + salt. This is the AAD, byte for byte.
const int _headerLength = 26;

/// Header plus nonce: where the ciphertext starts.
const int _payloadAt = _headerLength + _nonceLength; // 38

/// Header + nonce + tag: the shortest file that can possibly be valid.
const int _minLength = _payloadAt + _tagLength; // 54

/// Upper bound on `iterations` honoured when opening.
///
/// The tag covers `iterations`, so a tampered value would be rejected anyway —
/// but only *after* the KDF runs, and an attacker who sets it to 0xFFFFFFFF can
/// hang the restore for hours before that happens. Reject implausible counts up
/// front. A decade of Moore's law will not reach this ceiling for a phone.
const int _maxIterations = 10000000;

/// AES-256-GCM. Pure Dart on every platform, so a backup written on one phone
/// opens on another regardless of which crypto plugin that build happened to
/// link.
final AesGcm _aes = AesGcm.with256bits();

/// A container that is structurally invalid: wrong magic, too short to contain
/// a header, an unknown KDF, an implausible iteration count, a failing tag
/// **when the failure cannot be blamed on the passphrase**, or a payload that
/// does not decompress or parse.
///
/// Deliberately a plain class rather than an enum so callers can `catch (e)`
/// with `is` and get the specific type first.
class BackupCorrupt implements Exception {
  const BackupCorrupt(this.reason);

  /// Short, developer-facing; the UI owns the sentence the owner reads.
  final String reason;

  @override
  String toString() => 'BackupCorrupt: $reason';
}

/// The header was intact but the tag did not verify, which is what a mistyped
/// passphrase looks like.
///
/// This is the *common* case in the field: the owner types their passphrase at
/// the one moment they are already worried about losing their data. Telling
/// them "your backup is corrupt" here would be both wrong and frightening, so
/// it is a separate, sibling type rather than a subclass of [BackupCorrupt] —
/// no `catch` order can accidentally swallow it into a "file damaged" message.
///
/// A modified ciphertext byte lands here too, and that is honest rather than a
/// shortcoming: GCM proves "these bytes did not authenticate with this key" and
/// nothing more. Once the header is intact, a flipped payload bit and a typo in
/// the passphrase are the same observation to the decryptor. Rejection is the
/// security property that matters; the exact label cannot be recovered.
class BackupBadPassphrase implements Exception {
  const BackupBadPassphrase();

  @override
  String toString() => 'BackupBadPassphrase';
}

/// Written by a newer build than this one (header formatVersion > 1).
///
/// Separate from [BackupCorrupt] because the file is fine and the app is old:
/// the fix is "update the app", not "find another backup". Attempting a parse
/// anyway would misreport the problem.
class BackupFormatTooNew implements Exception {
  const BackupFormatTooNew(this.version);

  final int version;

  @override
  String toString() => 'BackupFormatTooNew: version $version';
}

/// Seals and opens the container described in the library comment.
abstract final class BackupCodec {
  /// Seals [payload] into container bytes under [passphrase].
  ///
  /// [iterations] exists so tests run in milliseconds; production callers omit
  /// it and get [kBackupIterations].
  ///
  /// Throws [ArgumentError] if [passphrase] is shorter than
  /// [kMinPassphraseLength], or if [iterations] is not a positive count that
  /// fits the 4-byte header field.
  static Future<Uint8List> seal(
    Map<String, Object?> payload,
    String passphrase, {
    int iterations = kBackupIterations,
  }) async {
    if (passphrase.length < kMinPassphraseLength) {
      throw ArgumentError.value(
        passphrase,
        'passphrase',
        'must be at least $kMinPassphraseLength characters',
      );
    }
    if (iterations < 1 || iterations > 0xFFFFFFFF) {
      throw ArgumentError.value(
        iterations,
        'iterations',
        'must be between 1 and 4294967295',
      );
    }

    final random = Random.secure();
    final salt = Uint8List.fromList(
      List<int>.generate(_saltLength, (_) => random.nextInt(256)),
    );
    // A fresh nonce per seal is not a nicety: reusing (key, nonce) in GCM
    // destroys confidentiality and forges tags. Salt *and* nonce are new every
    // call, so two seals of the same payload never share a keystream.
    final nonce = Uint8List.fromList(
      List<int>.generate(_nonceLength, (_) => random.nextInt(256)),
    );

    final header = Uint8List(_headerLength);
    header.setRange(0, _magicLength, _kMagic);
    header[_versionAt] = kBackupFormatVersion;
    header[_kdfIdAt] = _kKdfPbkdf2HmacSha256;
    final view = ByteData.sublistView(header);
    view.setUint32(_iterationsAt, iterations, Endian.big);
    header.setRange(_saltAt, _saltAt + _saltLength, salt);

    final key = await _deriveKey(passphrase, salt, iterations);

    // gzip first: a passbook is thousands of near-identical JSON rows and
    // compresses several-fold, which matters because the owner may be mailing
    // this file to themselves.
    final plaintext = gzip.encode(utf8.encode(jsonEncode(payload)));

    final box = await _aes.encrypt(
      plaintext,
      secretKey: key,
      nonce: nonce,
      aad: header,
    );

    final out = Uint8List(_payloadAt + box.cipherText.length + _tagLength);
    out.setRange(0, _headerLength, header);
    out.setRange(_headerLength, _payloadAt, nonce);
    out.setRange(_payloadAt, _payloadAt + box.cipherText.length, box.cipherText);
    out.setRange(
      _payloadAt + box.cipherText.length,
      out.length,
      box.mac.bytes,
    );
    return out;
  }

  /// Opens and verifies [bytes] with [passphrase].
  ///
  /// Throws only [BackupCorrupt], [BackupBadPassphrase] or
  /// [BackupFormatTooNew]. Anything the underlying libraries raise is caught and
  /// mapped, so a caller never has to know which crypto package is in use.
  static Future<Map<String, Object?>> open(
    Uint8List bytes,
    String passphrase,
  ) async {
    // Everything checkable before touching the passphrase. These are the cases
    // where "corrupt" is the true answer, so they are decided with no crypto at
    // all and cannot be confused with a passphrase problem.
    if (bytes.length < _minLength) {
      throw const BackupCorrupt('shorter than the smallest valid container');
    }
    for (var i = 0; i < _magicLength; i++) {
      if (bytes[i] != _kMagic[i]) {
        throw const BackupCorrupt('bad magic');
      }
    }

    final version = bytes[_versionAt];
    if (version > kBackupFormatVersion) {
      throw BackupFormatTooNew(version);
    }
    // version 0 never shipped; a zero here is a zeroed/flipped header, not an
    // older file this build could read.
    if (version != kBackupFormatVersion) {
      throw BackupCorrupt('unsupported format version $version');
    }

    final kdfId = bytes[_kdfIdAt];
    if (kdfId != _kKdfPbkdf2HmacSha256) {
      throw BackupCorrupt('unsupported kdf id $kdfId');
    }

    final iterations = ByteData.sublistView(bytes).getUint32(
      _iterationsAt,
      Endian.big,
    );
    if (iterations < 1 || iterations > _maxIterations) {
      throw BackupCorrupt('implausible iteration count $iterations');
    }

    final header = Uint8List.sublistView(bytes, 0, _headerLength);
    final salt = Uint8List.sublistView(bytes, _saltAt, _saltAt + _saltLength);
    final nonce = Uint8List.sublistView(bytes, _headerLength, _payloadAt);
    final cipherText = Uint8List.sublistView(bytes, _payloadAt, bytes.length - _tagLength);
    final tag = Uint8List.sublistView(bytes, bytes.length - _tagLength);

    final key = await _deriveKey(passphrase, salt, iterations);

    List<int> plaintext;
    try {
      final box = await _aes.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(tag)),
        secretKey: key,
        aad: header,
      );
      plaintext = box;
    } on SecretBoxAuthenticationError {
      // Header parsed and its AAD was accepted by the cipher; only the tag
      // failed. See [BackupBadPassphrase] for why that is not "corrupt".
      throw const BackupBadPassphrase();
    }

    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(gzip.decode(plaintext)));
    } on FormatException {
      // The tag verified, so these bytes came from a real seal with this
      // passphrase — a payload that will not inflate or parse means the writer
      // produced a bad file (or a bug), which is corruption, not a key problem.
      throw const BackupCorrupt('payload did not decompress or parse');
    } on Exception {
      throw const BackupCorrupt('payload did not decompress or parse');
    }

    if (decoded is! Map) {
      throw const BackupCorrupt('payload is not a JSON object');
    }
    try {
      return Map<String, Object?>.from(decoded);
    } on TypeError {
      throw const BackupCorrupt('payload has non-string keys');
    }
  }

  /// PBKDF2-HMAC-SHA256 → 32 bytes.
  static Future<SecretKey> _deriveKey(
    String passphrase,
    List<int> salt,
    int iterations,
  ) async {
    final kdf = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: _keyLength * 8,
    );
    return kdf.deriveKey(
      secretKey: SecretKey(utf8.encode(passphrase)),
      nonce: salt,
    );
  }
}
