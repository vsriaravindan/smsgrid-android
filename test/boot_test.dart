/// Boot: the app must become usable from the local store before any slow
/// platform check answers, and every preference must still load — in one query
/// instead of one round trip each.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:smsgrid/src/app_state.dart';
import 'package:smsgrid/src/core/rules.dart';
import 'package:smsgrid/src/data/store.dart';

const MethodChannel _kSmsChannel = MethodChannel('app.smsgrid/sms');
const MethodChannel _kPermissionChannel =
    MethodChannel('flutter.baseflow.com/permissions/methods');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('boot loads every preference in one pass and reaches ready while the role check is still pending',
      () async {
    final Directory dir = await Directory.systemTemp.createTemp('smsgrid_boot_');
    addTearDown(() => dir.delete(recursive: true));
    final Store store = await Store.open(path: '${dir.path}/boot.db');
    addTearDown(store.close);
    final RulesEngine engine =
        RulesEngine.fromJsonString(File('assets/rules.json').readAsStringSync());

    await store.setSetting('theme_mode', 'light');
    await store.setSetting('notify_enabled', 'false');
    await store.setSetting('hide_numbers', '1');
    await store.setSetting('biometric_balance_lock', '1');
    await store.setSetting('jio_banner_enabled', 'false');
    await store.setSetting('last_backup_at', '1700000000000');
    await store.setSetting('notified_codes', '3,7');
    await store.setSetting('rules_revision', kRulesRevision);

    // Hold the role report open: boot must not wait for it to paint the shell.
    final Completer<void> roleReportGate = Completer<void>();
    final TestDefaultBinaryMessenger messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_kSmsChannel, (MethodCall call) async {
      switch (call.method) {
        case 'smsRoleReport':
          await roleReportGate.future;
          return <String, Object?>{
            'sdk': 34,
            'package': 'app.smsgrid.smsgrid',
            'isDefault': false,
            'currentDefaultSms': 'com.google.android.apps.messaging',
          };
        case 'isDefaultSmsApp':
          return false;
        case 'canRequestDefaultSmsApp':
          return true;
        case 'consumeOpenIntent':
        case 'consumeComposeIntent':
          return null;
        case 'lookupContacts':
          return <String, String>{};
        case 'notificationsEnabled':
          return true;
        default:
          return null;
      }
    });
    messenger.setMockMethodCallHandler(_kPermissionChannel, (MethodCall call) async {
      if (call.method == 'checkPermissionStatus') return 1;
      return <Object?, Object?>{};
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(_kSmsChannel, null);
      messenger.setMockMethodCallHandler(_kPermissionChannel, null);
    });

    final AppState state = AppState(store: store, engine: engine);
    addTearDown(state.dispose);

    final Future<void> booting = state.boot();
    // Let the store reads and notification-status round trips settle without
    // ever completing the role report.
    for (int i = 0; i < 50 && state.phase != AppPhase.ready; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }

    expect(state.phase, AppPhase.ready,
        reason: 'the shell must paint from the store while Android checks the role');
    expect(state.isReady, isTrue);
    // Preferences came from the single allSettings() query.
    expect(state.themeMode, AppThemeMode.light);
    expect(state.notificationsEnabled, isFalse);
    expect(state.hideNumbers, isTrue);
    expect(state.biometricLock, isTrue);
    expect(state.jioBannerEnabled, isFalse);
    expect(state.lastBackupAt, 1700000000000);

    roleReportGate.complete();
    await booting;
    expect(state.roleReport['sdk'], 34,
        reason: 'the deferred role report still lands after boot returns');
  });
}
