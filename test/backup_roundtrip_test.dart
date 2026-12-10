import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/backup_codec.dart';
import 'package:smsgrid/src/data/store.dart';

late RulesEngine engine;

Future<Store> openStore(String path) => Store.open(path: path);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    engine = RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());
  });

  test('a real passbook round-trips through the encrypted file', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_file');
    addTearDown(() => dir.delete(recursive: true));
    final int now = DateTime.now().millisecondsSinceEpoch;

    final Store a = await openStore('${dir.path}/a.db');
    await a.ingest(
      externalId: 'sms_1',
      sender: 'VM-HDFCBK',
      body: 'Rs 2,499.00 debited from A/c XX4321 at AMAZON. Avl Bal INR 42,000.',
      receivedAt: now - 86400000,
      engine: engine,
    );
    await a.ingest(
      externalId: 'sms_2',
      sender: 'VM-HDFCBK',
      body: 'Your HDFC net banking OTP is 482913. Valid for 10 minutes.',
      receivedAt: now - 60000,
      engine: engine,
    );

    // Test-speed derivation; the real 210,000 is covered by the codec's own test.
    final Uint8List file = await a.exportBackup('correct horse battery', iterations: 1000);
    expect(file.length, greaterThan(26));
    // Nothing in the clear.
    final String ascii = String.fromCharCodes(file.where((int b) => b >= 32 && b < 127));
    expect(ascii.contains('AMAZON'), isFalse, reason: 'the merchant must not be readable');
    expect(ascii.contains('VM-HDFCBK'), isFalse);
    expect(ascii.contains('2499'), isFalse);
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');
    final BackupPreview preview = await b.inspectBackup(file, 'correct horse battery');
    expect(preview.messagesToAdd, 2);

    final Map<String, int> inserted = await b.applyBackup(preview.payload);
    expect(inserted['messages'], 2);
    expect((await b.messages()).length, 2);

    // Money survived the trip: the passbook still knows about the debit.
    final Map<String, Object?> ledger = await b.ledgerSummary();
    expect((ledger['debit'] as num).toDouble(), 2499.0);

    // Restoring the same file again adds nothing.
    final BackupPreview second = await b.inspectBackup(file, 'correct horse battery');
    expect(second.messagesToAdd, 0);
    await b.close();
  });

  test('a wrong passphrase fails before a single row is written', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_wrong');
    addTearDown(() => dir.delete(recursive: true));
    final int now = DateTime.now().millisecondsSinceEpoch;

    final Store a = await openStore('${dir.path}/a.db');
    await a.ingest(
      externalId: 'sms_1',
      sender: 'VM-TEST',
      body: 'Rs 100.00 debited from A/c XX4321 at SHOP. Avl Bal INR 900.',
      receivedAt: now,
      engine: engine,
    );
    final Uint8List file = await a.exportBackup('the right passphrase', iterations: 1000);
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');
    await expectLater(
      b.inspectBackup(file, 'the wrong passphrase'),
      throwsA(isA<BackupBadPassphrase>()),
    );
    final int rows = (await b.db.query('messages')).length;
    expect(rows, 0, reason: 'the target must be untouched');
    await b.close();
  });

  test('damage that is visible before decryption is reported as corruption', () async {
    final Directory dir = await Directory.systemTemp.createTemp('sgrid_dmg');
    addTearDown(() => dir.delete(recursive: true));

    final Store a = await openStore('${dir.path}/a.db');
    await a.ingest(
      externalId: 'sms_1',
      sender: 'VM-TEST',
      body: 'Rs 100.00 debited from A/c XX4321 at SHOP. Avl Bal INR 900.',
      receivedAt: DateTime.now().millisecondsSinceEpoch,
      engine: engine,
    );
    final Uint8List file = await a.exportBackup('the right passphrase', iterations: 1000);
    await a.close();

    final Store b = await openStore('${dir.path}/b.db');

    // A flipped ciphertext bit is NOT "corrupt" in a way the file can prove:
    // AES-GCM's tag fails identically for a tampered byte and a wrong key, so the
    // honest answer there is the passphrase error. What can be proven corrupt is
    // damage to the structure read before any crypto: magic, truncation, version.
    final Uint8List flipped = Uint8List.fromList(file);
    flipped[flipped.length - 20] ^= 0x01;
    await expectLater(
      b.inspectBackup(flipped, 'the right passphrase'),
      throwsA(isA<BackupBadPassphrase>()),
    );

    // Cutting a few bytes off a long file is not detectable either: the header is
    // still valid and the tag still fails, which is indistinguishable from a wrong
    // passphrase. Only a file too short to hold a header can be called corrupt
    // without the key.
    final Uint8List truncated = Uint8List.sublistView(file, 0, 20);
    await expectLater(
      b.inspectBackup(truncated, 'the right passphrase'),
      throwsA(isA<BackupCorrupt>()),
    );

    final Uint8List badMagic = Uint8List.fromList(file);
    badMagic[0] = 0x00;
    await expectLater(
      b.inspectBackup(badMagic, 'the right passphrase'),
      throwsA(isA<BackupCorrupt>()),
    );

    expect((await b.db.query('messages')).length, 0, reason: 'nothing was written');
    await b.close();
  });

  test('the backup file name carries the date it was made', () {
    expect(Store.backupFileName(at: DateTime(2026, 1, 5)), 'smsgrid-backup-20260105.sgrid');
    expect(Store.backupFileName(at: DateTime(2026, 12, 10)), 'smsgrid-backup-20261210.sgrid');
  });
}
