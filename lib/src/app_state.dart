/// App-wide state: the store, the rule engine, the sweep that keeps the local
/// database in step with the device inbox, and the preferences the UI reads.
///
/// One [AppState] instance is created in `main.dart` and passed down. Screens do
/// not own data; they read it through here and re-read after a mutation, which is
/// why every mutating method ends with a refresh instead of leaving stale counts
/// on screen.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException, rootBundle;
import 'package:local_auth/local_auth.dart';
import 'package:permission_handler/permission_handler.dart';

import 'core/reminder_body.dart';
import 'core/role_outcome.dart';
import 'core/rules.dart';
import 'core/sender_key.dart' show senderKey;
import 'core/sms_plans.dart';
import 'ui/format.dart' as ui_format;
import 'data/notifications.dart';
import 'data/sms_bridge.dart';
import 'data/store.dart';

/// Where the app is in its lifecycle, used to drive the first-run screen.
enum AppPhase {
  loading,
  needsPermission,
  permissionDenied,

  /// Denied with "don't ask again" — a request now returns instantly, so the UI
  /// has to send the user to system settings instead of re-prompting forever.
  permissionPermanentlyDenied,
  ready,
  error,
}

/// Theme preference. Three states, because "follow the system" is the default
/// people expect and a boolean cannot express it.
enum AppThemeMode { system, light, dark }

const String _kThemeKey = 'theme_mode';
const String _kNotifyKey = 'notify_enabled';
const String _kNotifyOtpKey = 'notify_otp';
const String _kNotifyRemindersKey = 'notify_reminders';
const String _kNotifyBackupKey = 'notify_backup';
const String _kNotifyHideContentKey = 'notify_hide_content';
const String _kSignatureKey = 'message_signature';
const String _kDefaultSimKey = 'default_sim_subscription_id';
const String _kTime24Key = 'time_24h';
const String _kFontScaleKey = 'font_scale';
const String kAutoBackupEnabledKey = 'auto_backup_enabled';
const String kAutoBackupLastKey = 'auto_backup_last_at';
const String kAutoBackupPassKey = 'auto_backup_passphrase';
const Duration kAutoBackupEvery = Duration(days: 7);
const String _kFullSweepKey = 'last_full_sweep';

/// Bumped whenever the shipped ruleset changes in a way that changes verdicts
/// for messages already stored. Kept beside the rule engine so the version and
/// its explanation live together.
const String kRulesRevision = '2026-12-27-corpus-audit';
const String _kRulesRevisionKey = 'rules_revision';

/// Epoch-ms of the last successful encrypted backup export.
const String kLastBackupKey = 'last_backup_at';

/// Persisted key for hiding every figure at a glance.
const String kHideNumbersKey = 'hide_numbers';

/// Persisted key for the Jio Daily Data strip in the inbox.
const String kJioBannerKey = 'jio_banner_enabled';

/// Persisted key for the fingerprint gate on balances.
const String kBiometricKey = 'biometric_balance_lock';

/// How often a sync re-reads the entire inbox instead of only what is new.
const Duration kFullSweepEvery = Duration(hours: 24);

/// Rows per provider page while sweeping. Visible for tests that prove the
/// paging and completion rules with small inboxes.
const int kSweepPage = 500;

/// The newest inbox messages one full sweep reads.
///
/// The app imports the recent window, as it always has; walking the whole
/// mailbox to pull in years of old SMS meant thousands of slow inserts against a
/// live UI — Money, Tracker and opening a message all waited behind them on the
/// owner's phone. A sweep that reads this window has done its job and starts the
/// 24-hour throttle; only an inbox that fits inside the window is reconciled.
const int kFullSweepMaxMessages = 3000;


// ignore_for_file: prefer_initializing_formals
class AppState extends ChangeNotifier {
  AppState({
    Store? store,
    SmsBridge? bridge,
    RulesEngine? engine,
    NotificationBridge? notifications,
  })  : _store = store,
        _engine = engine,
        _notifications = notifications ?? NotificationBridge() {
    // Built here rather than in the initializer list so the bridge can call back
    // into this object when the owner returns from the system role screen.
    _bridge = bridge ??
        SmsBridge(
          onRoleReturned: _onRoleReturned,
          onNotificationOpen: _onNotificationOpen,
          onDataChanged: _onNativeDataChanged,
        );
  }

  Store? _store;
  late final SmsBridge _bridge;
  RulesEngine? _engine;
  final NotificationBridge _notifications;

  /// Whether the system will let a reminder ring on the exact minute.
  ///
  /// Exposed for Settings, which shows it beside the armed alarms: a reminder
  /// whose alarm cannot be exact is one that may arrive late or not at all, and
  /// that is worth saying before it fails rather than after.
  Future<bool?> exactAlarmsAllowed() => _notifications.exactAlarmsAllowed();

  AppPhase phase = AppPhase.loading;
  String? error;
  bool busy = false;

  /// Set by [dispose]; deferred housekeeping can finish after the owner left.
  bool _disposed = false;

  /// The pending deferred daily sweep, cancelled on dispose.
  Timer? _deferredFullSweep;

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  /// Last-rendered Money and Tracker snapshots, keyed `money:<days>` / `tracker`.
  ///
  /// Loaded from the settings table in [_loadPrefs] so a cold start has them
  /// before any screen queries the database: the tab paints what it showed last
  /// time, then refreshes silently and overwrites the snapshot. A snapshot is
  /// only ever a paint shortcut — the database remains the truth.
  final Map<String, Map<String, Object?>> uiCache = <String, Map<String, Object?>>{};

  /// Bumped whenever snapshots are wiped wholesale. A write queued before the
  /// wipe must not land after it and resurrect data that was just replaced.
  int _uiCacheEpoch = 0;

  /// Per-key write chains, so two quick refreshes cannot persist out of order
  /// and leave the older snapshot on disk.
  final Map<String, Future<void>> _uiCacheWrites = <String, Future<void>>{};

  Map<String, Object?>? cachedUi(String key) => uiCache[key];

  /// Remember the view just rendered for [key] and persist it for the next cold
  /// start. A failed write is harmless and swallowed: the snapshot can be lost,
  /// never the data behind it.
  void putUiCache(String key, Map<String, Object?> snapshot) {
    if (_disposed) return;
    uiCache[key] = snapshot;
    final Store? s = _store;
    if (s == null) return;
    final int epoch = _uiCacheEpoch;
    final String encoded;
    try {
      encoded = jsonEncode(snapshot);
    } catch (_) {
      // A value JSON cannot carry (e.g. a non-finite number) costs only the
      // snapshot, never the screen that just rendered fine.
      return;
    }
    final Future<void> prev = _uiCacheWrites[key] ?? Future<void>.value();
    _uiCacheWrites[key] = prev.then((_) async {
      if (_disposed || epoch != _uiCacheEpoch) return;
      try {
        await s.setSetting('$kUiCachePrefix$key', encoded);
      } catch (_) {}
    });
  }

  /// Forget one snapshot (memory and disk) without touching the rest — used when
  /// a tab is showing a view the cache does not describe (Tracker history).
  void dropUiCache(String key) {
    uiCache.remove(key);
    final Store? s = _store;
    if (s == null) return;
    final int epoch = _uiCacheEpoch;
    final Future<void> prev = _uiCacheWrites[key] ?? Future<void>.value();
    _uiCacheWrites[key] = prev.then((_) async {
      if (_disposed || epoch != _uiCacheEpoch) return;
      try {
        await s.deleteSetting('$kUiCachePrefix$key');
      } catch (_) {}
    });
  }

  /// Wipe every snapshot — memory first, then drain queued writes (they no-op
  /// by epoch) and delete the persisted rows.
  Future<void> _wipeUiCache() async {
    uiCache.clear();
    _uiCacheEpoch++;
    await Future.wait(_uiCacheWrites.values.toList());
    try {
      await store.clearUiCache();
    } catch (_) {}
  }

  /// Data changed wholesale (restore, erase, demo add/remove): drop every
  /// snapshot — memory and disk — bump the version so kept-alive tabs reload,
  /// clear stale cards from the shade, and refresh what the shell shows.
  Future<void> onDataReplaced() async {
    await _wipeUiCache();
    dataVersion++;
    // Cards in the shade describe data that no longer exists. cancelAll also
    // drops the stored alarm list; scheduleReminders below re-arms it from the
    // new rows when notifications are on.
    try {
      await _notifications.cancelAll();
    } catch (_) {}
    try {
      await refreshCounts();
    } catch (_) {}
    try {
      await scheduleReminders();
    } catch (_) {}
    _safeNotify();
  }

  /// A native receiver (notification "Mark as read", reminder Done / Snooze)
  /// changed SQLite while the app was open: bump the version so kept-alive tabs
  /// reload, refresh the counters and re-arm alarms from the new state.
  void _onNativeDataChanged() {
    if (_disposed) return;
    dataVersion++;
    unawaited(() async {
      try {
        await refreshCounts();
      } catch (_) {}
      try {
        await scheduleReminders();
      } catch (_) {}
      _safeNotify();
    }());
  }

  /// The owner read or hid this conversation in the app: drop its notification
  /// card so the shade does not keep claiming unread messages.
  Future<void> dismissConversationNotification(String sender) async {
    try {
      await _notifications.cancelConversation(sender);
    } catch (_) {}
  }

  /// Messages ingested in the last sweep, for the "Imported N" hint.
  int lastImported = 0;

  /// Messages the last full sweep found gone from the device.
  int lastRemoved = 0;

  /// A recoverable failure from the last sync. Cleared on the next success.
  String? lastError;

  /// Bumped whenever the stored messages change.
  ///
  /// The inbox watches this instead of reloading on every notification, so a new
  /// SMS shows up on its own while an unrelated state change (a tapped toggle, a
  /// theme switch) does not trigger a refetch.
  int dataVersion = 0;

  /// A compose request handed over by an `sms:` intent, waiting to be shown.
  ({String to, String body})? pendingCompose;
  int deviceCount = 0;
  int localCount = 0;
  int unreadCount = 0;

  AppThemeMode themeMode = AppThemeMode.system;
  bool notificationsEnabled = true;
  bool otpNotificationsEnabled = true;
  bool reminderNotificationsEnabled = true;
  bool backupNotificationsEnabled = true;
  bool hideNotificationContent = false;

  /// Outgoing SMS signature; empty means none is appended.
  String messageSignature = '';
  List<String> quickReplies = List<String>.from(Store.kDefaultQuickReplies);
  static const List<String> defaultQuickReplies = Store.kDefaultQuickReplies;

  /// Selected subscription id for outgoing SMS; null follows the system default.
  int? defaultSimSubscriptionId;

  /// 24-hour clock and in-app text scale.
  bool use24Hour = false;
  double fontScale = 1.0;

  /// Opt-in automatic encrypted backup to Downloads/SMSGrid.
  bool autoBackupEnabled = false;
  int? autoBackupLastAt;

  /// When the owner last wrote an encrypted backup; null if never.
  int? lastBackupAt;

  Timer? _watchTimer;

  /// True once a sync has completed at least once, so the UI can distinguish
  /// "no messages yet" from "we have not looked yet".
  bool synced = false;

  Store get store {
    final Store? s = _store;
    if (s == null) throw StateError('store not initialised');
    return s;
  }

  /// The platform bridge, for the one screen that sends.
  SmsBridge get bridge => _bridge;

  RulesEngine get engine {
    final RulesEngine? e = _engine;
    if (e == null) throw StateError('rules not loaded');
    return e;
  }

  bool get isReady => _store != null && _engine != null;

  /// Codes already rung, so a resume cannot ring the same one again.
  ///
  /// The app has had exactly this bug before: something that runs on every
  /// resume re-posted a notification, and the owner got the same one-time code
  /// on the lock screen every time they opened the app. A code is announced once.
  final Set<int> _notifiedCodeIds = <int>{};

  /// The id of the last code this session rang, kept beside the set so a single
  /// value answers "what did we last tell them about?" in a debugger or a log.
  int? lastNotifiedCodeId;

  /// Post one notification for the code that matters most right now.
  ///
  /// `recentlyLiveCodes` returns codes expiring inside the next ten minutes,
  /// soonest first, so the one about to die is the one that gets the shade.
  ///
  /// **Every** live code is marked as announced, but only one is posted — the
  /// soonest among those this process has not seen before. Marking the whole set
  /// is what keeps a resume quiet: a second sweep finds nothing new and posts
  /// nothing. Posting each unseen code in turn would look identical on the first
  /// call and then trickle three notifications into the shade on three resumes,
  /// which is the same annoyance with a longer fuse.
  ///
  /// [silent] marks the live codes as already announced without posting
  /// anything — the fresh-install and first-sweep case.
  Future<void> notifyLiveCodes({bool silent = false}) async {
    if (!notificationsEnabled || !otpNotificationsEnabled) return;
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> codes = await store.recentlyLiveCodes(nowMs: now);
    if (codes.isEmpty) return;

    final List<Map<String, Object?>> fresh = <Map<String, Object?>>[];
    for (final Map<String, Object?> c in codes) {
      final int id = ((c['id'] as num?) ?? 0).toInt();
      if (id == 0) continue;
      if (_notifiedCodeIds.add(id)) fresh.add(c);
    }
    await _persistNotifiedCodes();
    if (silent || fresh.isEmpty) return;

    final Map<String, Object?> next = fresh.first;
    final int id = ((next['id'] as num?) ?? 0).toInt();
    final String code = '${next['code'] ?? ''}';
    final String sender = '${next['sender'] ?? ''}';
    if (code.isEmpty) return;
    final int expires = ((next['expires_at'] as num?) ?? now).toInt();
    final int minutes = ((expires - now) / 60000).ceil().clamp(1, 99);

    lastNotifiedCodeId = id;
    await _notifications.showNow(
      id: id,
      title: sender.isEmpty ? 'One-time code' : 'Code from $sender',
      body: '$code · valid for $minutes min',
      code: code,
      expiresAt: expires,
    );
  }

  /// Push the soonest-expiring live code to the home-screen widget.
  Future<void> updateOtpWidget() async {
    try {
      final List<Map<String, Object?>> codes =
          await store.activeCodes(nowMs: DateTime.now().millisecondsSinceEpoch);
      if (codes.isEmpty) {
        await _notifications.updateOtpWidget(code: '', sender: '');
        return;
      }
      final Map<String, Object?> c = codes.first;
      await _notifications.updateOtpWidget(
        code: '${c['code'] ?? ''}',
        sender: '${c['sender'] ?? ''}',
        purpose: '${c['purpose'] ?? ''}',
        expiresAt: (c['expires_at'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      // A widget snapshot is a convenience; failure must not affect a sync.
    }
  }

  Future<void> _loadNotifiedCodes() async {
    final String raw = await store.getSetting('notified_codes') ?? '';
    for (final String part in raw.split(',')) {
      final int? id = int.tryParse(part);
      if (id != null) _notifiedCodeIds.add(id);
    }
  }

  Future<void> _persistNotifiedCodes() async {
    await store.setSetting('notified_codes', _notifiedCodeIds.join(','));
  }

  /// Load preferences, the ruleset and the database. Safe to call repeatedly.
  Future<void> boot() async {
    // `ready` is the flag, not `isReady`: a state handed a store and engine (in
    // tests, or a restored session) has not run its preferences pass yet.
    if (phase == AppPhase.ready) return;
    phase = AppPhase.loading;
    notifyListeners();
    try {
      _engine ??= RulesEngine.fromJsonString(await rootBundle.loadString('assets/rules.json'));
      _store ??= await Store.open();
      await _loadPrefs();
    } catch (e) {
      phase = AppPhase.error;
      error = e.toString();
      notifyListeners();
      return;
    }
    // Rules and preferences are in hand, so the stored inbox can be drawn now.
    // Nothing below may hold the splash closed for a platform round trip or a
    // full-table re-sort.
    phase = AppPhase.ready;
    notifyListeners();
    // Still awaited before boot returns: the launch flow reads the role right
    // after boot to decide whether to offer it, and the counts are two cheap
    // indexed queries the first screen shows beside its heading.
    try {
      await refreshCounts();
    } catch (_) {}
    // Message alerts are posted by the native receiver, so the grant has to be
    // asked for here — not from the bill-reminder path, which returns early
    // when that toggle is off and would leave alerts silently suppressed.
    try {
      await _ensureNotificationPermission();
    } catch (_) {}
    try {
      await _bridge.setNotificationsEnabled(notificationsEnabled);
      await mirrorNotificationPolicy();
      await syncScheduledSms();
      unawaited(runAutoBackupIfDue());
    } catch (_) {}
    try {
      await refreshDefaultSmsApp();
    } catch (_) {}
    notifyListeners();
    unawaited(_afterReady());
  }

  /// Housekeeping that no first-screen element waits for.
  ///
  /// A biometric capability check is a bound IPC to the biometric service and a
  /// ruleset change re-sorts every stored message in one transaction. Both used
  /// to sit between the splash and the inbox on every launch that followed an
  /// update; neither changes what the first frame shows.
  Future<void> _afterReady() async {
    try {
      await checkComposeIntent();
      await checkNotificationOpen();
      await checkShortcutIntent();
    } catch (_) {}
    try {
      await checkBiometrics();
    } catch (_) {
      biometricsAvailable = false;
    }
    try {
      final String? rulesRev = await store.getSetting(_kRulesRevisionKey);
      if (rulesRev != kRulesRevision) {
        // When the shipped ruleset changes with a release, the messages already
        // on the phone keep the category an older build gave them until the
        // owner finds "Re-run classification" in Settings. Re-sort them once
        // here so a corpus-audit fix (Indian Bank's header, -P promotions, Jio
        // data alerts, courier OTPs) reaches the imported history too. Rows the
        // owner corrected carry confidence 1.0 and are left alone.
        await reclassifyAll();
        await store.setSetting(_kRulesRevisionKey, kRulesRevision);
      }
    } catch (_) {
      // The revision is stamped only after a successful pass, so a failed
      // re-sort retries on the next launch instead of being silently skipped.
    }
    _safeNotify();
  }

  Future<void> _loadPrefs() async {
    // One SELECT for every preference: eight sequential reads were eight round
    // trips across the platform channel before the first frame.
    final Map<String, String> prefs = await store.allSettings();
    themeMode = AppThemeMode.values.firstWhere(
      (AppThemeMode m) => m.name == prefs[_kThemeKey],
      orElse: () => AppThemeMode.dark,
    );
    notificationsEnabled = prefs[_kNotifyKey] != 'false';
    otpNotificationsEnabled = prefs[_kNotifyOtpKey] != 'false';
    reminderNotificationsEnabled = prefs[_kNotifyRemindersKey] != 'false';
    backupNotificationsEnabled = prefs[_kNotifyBackupKey] != 'false';
    hideNotificationContent = prefs[_kNotifyHideContentKey] == 'true';
    messageSignature = prefs[_kSignatureKey] ?? '';
    defaultSimSubscriptionId = int.tryParse(prefs[_kDefaultSimKey] ?? '');
    use24Hour = prefs[_kTime24Key] == 'true';
    ui_format.use24HourFormat = use24Hour;
    fontScale = double.tryParse(prefs[_kFontScaleKey] ?? '')?.clamp(0.85, 1.35) ?? 1.0;
    autoBackupEnabled = prefs[kAutoBackupEnabledKey] == 'true';
    autoBackupLastAt = int.tryParse(prefs[kAutoBackupLastKey] ?? '');
    quickReplies = await store.quickReplies();
    lastBackupAt = int.tryParse(prefs[kLastBackupKey] ?? '');
    biometricLock = prefs[kBiometricKey] == '1';
    // A lock that cannot be satisfied would hide the balance forever, so it is
    // switched off when the device has no enrolled fingerprint — checked after
    // the first frame by checkBiometrics.
    hideNumbers = prefs[kHideNumbersKey] == '1';
    jioBannerEnabled = prefs[kJioBannerKey] != 'false';
    _notifiedCodeIds
      ..clear()
      ..addAll(<int>[
        for (final String part in (prefs['notified_codes'] ?? '').split(','))
          if (int.tryParse(part) case final int id) id,
      ]);
    // The same SELECT carries the persisted Money/Tracker snapshots: parsing
    // them is a few milliseconds and saves every cold start from re-querying
    // (and re-showing a spinner on) the two tabs before they can paint.
    uiCache.clear();
    for (final MapEntry<String, String> entry in prefs.entries) {
      if (!entry.key.startsWith(kUiCachePrefix)) continue;
      try {
        final Object? decoded = jsonDecode(entry.value);
        if (decoded is Map) {
          uiCache[entry.key.substring(kUiCachePrefix.length)] =
              <String, Object?>{
                for (final MapEntry<Object?, Object?> e in decoded.entries)
                  '${e.key}': e.value,
              };
        }
      } catch (_) {
        // A damaged snapshot is skipped; the screen simply loads from the store.
      }
    }
  }

  Future<void> setThemeMode(AppThemeMode mode) async {
    if (themeMode == mode) return;
    themeMode = mode;
    notifyListeners();
    await store.setSetting(_kThemeKey, mode.name);
  }

  Future<void> setNotificationsEnabled(bool enabled) async {
    notificationsEnabled = enabled;
    notifyListeners();
    await store.setSetting(_kNotifyKey, enabled ? 'true' : 'false');
    // Copy it to native storage: the receiver posts message alerts with the app
    // closed, so it cannot read the Dart-side setting on its own.
    await _bridge.setNotificationsEnabled(enabled);
    await mirrorNotificationPolicy();
    if (enabled) {
      await Permission.notification.request();
      await scheduleReminders();
    } else {
      await _notifications.cancelAll();
    }
  }

  Future<void> setOtpNotificationsEnabled(bool enabled) async {
    otpNotificationsEnabled = enabled;
    await store.setSetting(_kNotifyOtpKey, enabled ? 'true' : 'false');
    await mirrorNotificationPolicy();
    notifyListeners();
  }

  Future<void> setReminderNotificationsEnabled(bool enabled) async {
    reminderNotificationsEnabled = enabled;
    await store.setSetting(_kNotifyRemindersKey, enabled ? 'true' : 'false');
    await mirrorNotificationPolicy();
    if (enabled) {
      await scheduleReminders();
    }
    notifyListeners();
  }

  Future<void> setBackupNotificationsEnabled(bool enabled) async {
    backupNotificationsEnabled = enabled;
    await store.setSetting(_kNotifyBackupKey, enabled ? 'true' : 'false');
    await mirrorNotificationPolicy();
    notifyListeners();
  }

  Future<void> setHideNotificationContent(bool hide) async {
    hideNotificationContent = hide;
    await store.setSetting(_kNotifyHideContentKey, hide ? 'true' : 'false');
    await mirrorNotificationPolicy();
    notifyListeners();
  }

  Future<void> setMessageSignature(String value) async {
    messageSignature = value.trim();
    await store.setSetting(_kSignatureKey, messageSignature);
    notifyListeners();
  }

  Future<void> setDefaultSimSubscriptionId(int? id) async {
    defaultSimSubscriptionId = id;
    if (id == null) {
      await store.deleteSetting(_kDefaultSimKey);
    } else {
      await store.setSetting(_kDefaultSimKey, '$id');
    }
    notifyListeners();
  }

  Future<void> setUse24Hour(bool value) async {
    use24Hour = value;
    ui_format.use24HourFormat = value;
    await store.setSetting(_kTime24Key, value ? 'true' : 'false');
    notifyListeners();
  }

  Future<void> setFontScale(double value) async {
    fontScale = value.clamp(0.85, 1.35);
    await store.setSetting(_kFontScaleKey, '$fontScale');
    notifyListeners();
  }

  Future<void> setQuickReplies(List<String> replies) async {
    quickReplies = <String>[
      for (final String r in replies)
        if (r.trim().isNotEmpty) r.trim(),
    ];
    await store.setQuickReplies(quickReplies);
    await _bridge.setQuickReplies(quickReplies);
    notifyListeners();
  }

  /// Push every native-side notification policy in one place.
  Future<void> mirrorNotificationPolicy() async {
    final bool master = notificationsEnabled;
    await _bridge.setNotificationPolicy(
      messages: master,
      otp: master && otpNotificationsEnabled,
      reminders: master && reminderNotificationsEnabled,
      backup: master && backupNotificationsEnabled,
      hideContent: hideNotificationContent,
    );
    await _bridge.setQuickReplies(quickReplies);
    await refreshSuppressedSenders();
  }

  /// Turn automatic weekly backups on (storing the passphrase in Android
  /// Keystore) or off (deleting it).
  Future<bool> setAutoBackup(bool enabled, {String? passphrase}) async {
    if (enabled) {
      final String pass = (passphrase ?? '').trim();
      if (pass.length < 8) return false;
      final bool stored = await _bridge.secureSet(kAutoBackupPassKey, pass);
      if (!stored) return false;
      autoBackupEnabled = true;
      await store.setSetting(kAutoBackupEnabledKey, 'true');
    } else {
      autoBackupEnabled = false;
      await store.setSetting(kAutoBackupEnabledKey, 'false');
      await _bridge.secureDelete(kAutoBackupPassKey);
    }
    notifyListeners();
    return true;
  }

  /// Run an encrypted backup into Downloads/SMSGrid when one is due. Called on
  /// launch/resume; returns the saved path or null.
  Future<String?> runAutoBackupIfDue({bool force = false}) async {
    if (!isReady || !autoBackupEnabled) return null;
    final int now = DateTime.now().millisecondsSinceEpoch;
    final int? last = autoBackupLastAt;
    if (!force && last != null && now - last < kAutoBackupEvery.inMilliseconds) {
      return null;
    }
    try {
      final String? pass = await _bridge.secureGet(kAutoBackupPassKey);
      if (pass == null || pass.length < 8) return null;
      final Uint8List bytes = await store.exportBackup(pass);
      final String name = Store.backupFileName();
      final String? saved = await _bridge.saveAutoBackup(name, bytes);
      if (saved == null) return null;
      autoBackupLastAt = now;
      await store.setSetting(kAutoBackupLastKey, '$now');
      await recordBackupNow();
      return saved;
    } catch (_) {
      // A failed automatic backup must never break launch; the two-week nudge
      // and the Backup screen still tell the owner their last good copy.
      return null;
    }
  }

  PlanCatalog? _planCatalog;

  /// The bundled offline prepaid plan catalog (Jio, Airtel, Vi). Loaded once
  /// and kept for the session.
  Future<PlanCatalog> planCatalog() async {
    return _planCatalog ??= PlanCatalog.fromJsonString(
      await rootBundle.loadString('assets/plans.json'),
    );
  }

  /// What the PNR Status confirmation should say about the cost of the 139
  /// SMS, based on the owner's carrier and plan messages. Never throws: a
  /// missing catalog or store error falls back to standard charges.
  Future<SmsPlanAdvice> pnrSmsAdvice({int? nowMs}) async {
    try {
      final PlanCatalog catalog = await planCatalog();
      final List<Map<String, Object?>> rows = await store.smsPlanMessages();
      return advisePnrSms(
        rows: rows,
        catalog: catalog,
        nowMs: nowMs ?? DateTime.now().millisecondsSinceEpoch,
      );
    } catch (_) {
      return const SmsPlanAdvice.unknown();
    }
  }

  /// Send `PNR <pnr>` to 139 (Indian Railways) and remember when it was asked.
  /// Returns null on success or the owner-facing error sentence.
  Future<String?> sendPnrStatusQuery({
    required int reminderId,
    required String pnr,
  }) async {
    final String clean = pnr.trim().toUpperCase();
    if (clean.isEmpty) return 'This booking has no PNR to check.';
    bool granted = false;
    try {
      granted = (await Permission.sms.request()).isGranted;
    } on MissingPluginException {
      granted = false;
    } on PlatformException {
      granted = false;
    } catch (_) {
      granted = false;
    }
    if (!granted) {
      return 'SMS permission was not granted. Allow SMS in system settings to check PNR status.';
    }
    try {
      await _bridge.sendStatusSms(
        '139',
        'PNR $clean',
        subscriptionId: defaultSimSubscriptionId,
      );
    } on SmsSendException catch (error) {
      return error.message;
    } catch (error) {
      return error.toString();
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    try {
      await store.markPnrChecked(reminderId, now);
    } catch (_) {}
    dataVersion++;
    notifyListeners();
    return null;
  }

  /// Re-arm every pending scheduled SMS (after boot/resume or a restore).
  Future<void> syncScheduledSms() async {
    if (!isReady) return;
    try {
      final List<Map<String, Object?>> rows =
          await store.scheduledSms(pendingOnly: true);
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (final Map<String, Object?> r in rows) {
        final int? at = (r['send_at'] as num?)?.toInt();
        if (at == null || at <= now) continue;
        final int id = ((r['id'] as num?) ?? 0).toInt();
        final String to = '${r['to_address'] ?? ''}';
        final String body = '${r['body'] ?? ''}';
        if (id <= 0 || to.isEmpty || body.isEmpty) continue;
        await _bridge.scheduleSms(
          id: id,
          atMs: at,
          to: to,
          body: body,
          subscriptionId: (r['subscription_id'] as num?)?.toInt(),
        );
      }
    } catch (_) {}
  }

  /// Recompute the single place that decides which senders may not alert, and
  /// mirror it natively. Called on boot and after any mute/block change.
  Future<void> refreshSuppressedSenders() async {
    if (!isReady) return;
    try {
      final List<Map<String, Object?>> rows = await store.sendersWithFlags();
      final List<String> keys = <String>[];
      for (final Map<String, Object?> row in rows) {
        final bool muted = ((row['muted'] as num?) ?? 0).toInt() == 1;
        final bool blocked = ((row['blocked'] as num?) ?? 0).toInt() == 1;
        if (!muted && !blocked) continue;
        final String address = '${row['address'] ?? ''}'.trim();
        if (address.isEmpty) continue;
        keys.add(senderKey(address));
        keys.add(address);
      }
      await _bridge.setSuppressedSenders(keys.toSet().toList());
    } catch (_) {
      // Mirroring is best-effort; Dart still filters notifications it posts.
    }
  }

  /// Remember a successful backup and arm the two-week nudge.
  ///
  /// `allowBackup=false` means the phone's own backup never carries the
  /// database, so a backup file is the only recovery path. A reminder after two
  /// weeks is the difference between having a file and having a stale one.
  Future<void> recordBackupNow() async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    lastBackupAt = now;
    await store.setSetting(kLastBackupKey, '$now');
    if (notificationsEnabled && backupNotificationsEnabled) {
      await _notifications.scheduleBackupReminder(
        now + const Duration(days: 14).inMilliseconds,
      );
    }
    notifyListeners();
  }

  /// How long the encrypted backup has been waiting, in whole days.
  int? get backupAgeDays {
    final int? at = lastBackupAt;
    if (at == null) return null;
    return ((DateTime.now().millisecondsSinceEpoch - at) / 86400000).floor();
  }

  /// Hide balances behind a fingerprint until the owner unlocks them.
  ///
  /// Only balances: hiding every figure would make the app useless, and the point
  /// is that someone glancing at your phone learns nothing about your money.
  bool biometricLock = false;

  /// True once the current session has proved the fingerprint.
  bool balanceUnlocked = false;

  /// Hide every figure in the app, not just balances.
  ///
  /// For showing someone a message without also showing what you paid for it.
  bool hideNumbers = false;

  /// Every figure is masked only when the owner turned on "Hide all figures".
  bool get numbersHidden => hideNumbers;

  /// Account balances are masked when all figures are hidden, or when the
  /// fingerprint lock is armed and this session has not proved itself yet.
  ///
  /// Kept separate from [numbersHidden] because the fingerprint switch promises
  /// that only balances hide while amounts and totals still show — and tying the
  /// two together masked every figure in the app after enabling it, with no
  /// reveal control on the Tracker at all.
  bool get balancesHidden =>
      hideNumbers || (biometricLock && !balanceUnlocked);

  /// Whether this device has any enrolled biometric.
  bool biometricsAvailable = false;

  /// True when the OS currently treats SMSGrid as the default SMS app.
  bool isDefaultSmsApp = false;

  /// False on Android 9 and older, where there is no role prompt and the user has
  /// to go through Settings by hand.
  bool canRequestDefaultSmsRole = true;

  /// Re-read the OS role. Cheap, so it is safe on every resume.
  /// Other SMS apps installed with RECEIVE_SMS permission. Android still sends
  /// them SMS_RECEIVED when SMSGrid is default, so Settings names them and offers
  /// a one-tap jump to their notification settings.
  List<Map<String, String>> otherSmsApps = <Map<String, String>>[];

  /// Open the OS notification settings for [package] (another SMS app).
  Future<bool> openAppNotificationSettings(String package) =>
      _bridge.openAppNotificationSettings(package);

  Future<void> refreshDefaultSmsApp() async {
    final bool value = await _bridge.isDefaultSmsApp();
    canRequestDefaultSmsRole = await _bridge.canRequestDefaultSmsApp();
    final bool changed = value != isDefaultSmsApp;
    isDefaultSmsApp = value;
    try {
      otherSmsApps = await _bridge.otherSmsApps();
    } catch (_) {
      otherSmsApps = <Map<String, String>>[];
    }
    // Also refresh the diagnostic, so the settings card can show the device's
    // verdict without the user having to tap the button first.
    await refreshRoleReport();
    if (changed) notifyListeners();
  }

  /// What the platform said when the role was requested, so the UI can be honest.
  String lastRoleOutcome = '';

  /// What this device thinks of our eligibility, requirement by requirement.
  Map<String, Object?> roleReport = <String, Object?>{};

  Future<void> checkBiometrics() async {
    final bool hadBiometrics = biometricsAvailable;
    final bool wasLocked = biometricLock;
    try {
      final LocalAuthentication auth = LocalAuthentication();
      biometricsAvailable =
          await auth.canCheckBiometrics || await auth.isDeviceSupported();
    } catch (_) {
      biometricsAvailable = false;
    }
    if (biometricLock && !biometricsAvailable) {
      biometricLock = false;
      balanceUnlocked = true;
      await store.setSetting(kBiometricKey, '0');
    }
    // The check now finishes after the first frame, so Settings has to be told
    // when the answer differs from what it painted with.
    if (biometricsAvailable != hadBiometrics || biometricLock != wasLocked) {
      _safeNotify();
    }
  }

  Future<void> setHideNumbers(bool value) async {
    if (hideNumbers == value) return;
    hideNumbers = value;
    notifyListeners();
    await store.setSetting(kHideNumbersKey, value ? '1' : '0');
  }

  Future<void> toggleHideNumbers() => setHideNumbers(!hideNumbers);

  /// Bring the figures back: turns off "Hide all figures", and if the
  /// fingerprint lock is armed and still locked, asks for the fingerprint first.
  /// Returns false only when that prompt was cancelled or failed.
  Future<bool> showFigures() async {
    if (biometricLock && !balanceUnlocked) {
      final bool ok = await unlockBalance();
      if (!ok) return false;
    }
    await setHideNumbers(false);
    return true;
  }

  /// Whether the Jio Daily Data strip is shown at the top of the inbox.
  /// Only the strip's visibility changes; Jio messages and their history stay
  /// in the app either way, so turning it back on loses nothing.
  bool jioBannerEnabled = true;

  Future<void> setJioBannerEnabled(bool value) async {
    if (jioBannerEnabled == value) return;
    jioBannerEnabled = value;
    notifyListeners();
    await store.setSetting(kJioBannerKey, value ? 'true' : 'false');
  }

  Future<void> setBiometricLock(bool value) async {
    if (value && !biometricsAvailable) return;
    biometricLock = value;
    // Turning it on does not immediately reveal anything; turning it off does.
    balanceUnlocked = !value;
    await store.setSetting(kBiometricKey, value ? '1' : '0');
    notifyListeners();
  }

  /// Ask for the fingerprint. Returns true when the balance may be shown.
  Future<bool> unlockBalance() async {
    if (!biometricLock || balanceUnlocked) {
      balanceUnlocked = true;
      notifyListeners();
      return true;
    }
    try {
      final LocalAuthentication auth = LocalAuthentication();
      final bool ok = await auth.authenticate(
        localizedReason: 'Unlock to show your balances',
        // biometricOnly stays false so the device PIN also works: a wet or
        // injured finger should not lock you out of your own balance.
        biometricOnly: false,
        persistAcrossBackgrounding: true,
      );
      if (ok) balanceUnlocked = true;
      notifyListeners();
      return ok;
    } catch (_) {
      return false;
    }
  }

  /// Re-hide the balance, for when the app goes to the background.
  void lockBalanceAgain() {
    if (!biometricLock) return;
    balanceUnlocked = false;
    notifyListeners();
  }

  /// Show the system's own prompt for the SMS role.
  Future<String> requestDefaultSmsApp() async {
    final String outcome = await _bridge.requestDefaultSmsApp();
    lastRoleOutcome = outcome;
    await refreshDefaultSmsApp();
    await refreshRoleReport();
    notifyListeners();
    return outcome;
  }

  /// True once this launch has offered the role prompt.
  ///
  /// "Once per launch, at most" is the whole rule: a dialog that reappears while
  /// the owner is reading a message is worse than no dialog, and Android refuses a
  /// repeated request from the same activity anyway.
  bool rolePromptedThisLaunch = false;

  /// The outcome of the launch-time request, empty until it has run.
  String launchRoleOutcome = '';

  /// Ask to be the default SMS app because the app was *launched*, not tapped.
  ///
  /// Before this, `requestDefaultSmsApp` had exactly one caller — a button in
  /// Settings — so a fresh install read the inbox, showed its permission screen
  /// and then sat as a non-default SMS app indefinitely while Android routed every
  /// new message elsewhere. The owner's words: "like other apps i want to show it
  /// automatically rather than manual change."
  ///
  /// This is the standard, legitimate pattern: the request is user-initiated by
  /// the app being on screen, it goes through the platform's own
  /// `RoleManager.createRequestRoleIntent` (or `ACTION_CHANGE_DEFAULT` below
  /// Android 10), and nothing attempts to grant the role silently — that is
  /// impossible on Android and a policy violation besides.
  ///
  /// Returns the platform's outcome code, or an empty string when no prompt was
  /// offered. [canAsk] is the caller's judgement that the screen is in a state
  /// where a dialog makes sense (not mid-message, not already default); the
  /// once-per-launch flag is enforced here so no caller can turn it into a loop.
  Future<String> offerDefaultSmsRole({bool canAsk = true}) async {
    if (rolePromptedThisLaunch) return '';
    if (!isReady) return '';
    if (!canAsk) return '';
    // Re-read the role first: the owner may have granted it in Android settings
    // since the last check, and asking then would be a dialog about nothing.
    await refreshDefaultSmsApp();
    if (isDefaultSmsApp) {
      rolePromptedThisLaunch = true;
      return '';
    }
    // Settlement below Android 10 has no role manager; `canRequestDefaultSmsApp`
    // reports that, and `requestDefaultSmsApp` then falls through to the older
    // change-app dialog, so the flag is only used to skip a phone that can do
    // neither and would answer 'unsupported' every time.
    rolePromptedThisLaunch = true;
    final String outcome = await requestDefaultSmsApp();
    launchRoleOutcome = outcome;
    notifyListeners();
    return outcome;
  }

  /// Refuse to ask again for the rest of this launch.
  ///
  /// Called when the owner answers the dialog: granted or declined, the answer
  /// stands until the next launch. Named separately from the flag so the intent is
  /// visible at the call site that reacts to the answer.
  void settleRolePrompt() {
    rolePromptedThisLaunch = true;
  }

  /// The sentence that belongs on the launch screen after the role prompt.
  ///
  /// One line, never a wall. Empty when there is nothing to say — already default,
  /// or the owner has not been asked yet — because a healthy install should not
  /// carry a status line about the role at all.
  String get launchRoleNote {
    if (isDefaultSmsApp) return '';
    if (rolePromptedThisLaunch) {
      // The owner answered and the app is still not the default. Say so once.
      return 'Not the default SMS app yet — new messages keep going to '
          '${currentDefaultSms.isEmpty || currentDefaultSms == 'none' ? 'another app' : prettySmsPackage(currentDefaultSms)}. '
          'Settings → Messages has the button.';
    }
    return '';
  }

  /// True when the launch screen should say the role prompt did not appear.
  ///
  /// Some Android 13 skins (MIUI, Realme, ColorOS) swallow the role intent and
  /// come back with nothing shown. `SmsRoles.requestRole` already reports which
  /// path ran, so the screen can name the workaround instead of leaving the owner
  /// with a dialog that never came.
  bool get rolePromptSwallowedOnLaunch =>
      !isDefaultSmsApp &&
      launchRoleOutcome.isNotEmpty &&
      (launchRoleOutcome.startsWith('role_error') ||
          launchRoleOutcome.startsWith('change_dialog_no_role') ||
          launchRoleOutcome.startsWith('role_unavailable') ||
          launchRoleOutcome.startsWith('no_change_dialog') ||
          launchRoleOutcome == 'unsupported');

  /// What this app can claim about its own SMS role, in one line.
  ///
  /// Deliberately reports only what the platform said. There is no device on this
  /// machine, so nothing here may imply the dialog was seen.
  String get roleStatusSummary {
    if (isDefaultSmsApp) return 'SMSGrid is the default SMS app.';
    final String who = currentDefaultSms.isEmpty || currentDefaultSms == 'none'
        ? 'no app at all'
        : prettySmsPackage(currentDefaultSms);
    if (launchRoleOutcome.isEmpty) return 'Android is using $who.';
    return 'Android asked for the SMS app on launch: $launchRoleOutcome · using $who.';
  }

  /// The owner came back from Android's "choose your SMS app" screen.
  ///
  /// This is the answer the button could never give before: the request returns
  /// immediately, long before the user chooses, so "nothing happened" and "a
  /// sheet appeared and was dismissed" looked identical.
  Future<void> _onRoleReturned(Map<String, Object?> result) async {
    lastRoleOutcome =
        result['isDefault'] == true ? 'returned:granted' : 'returned:not_default';
    // The owner answered — granted or declined. Either way the launch prompt is
    // settled: asking again would be a dialog about a question already answered.
    settleRolePrompt();
    await refreshDefaultSmsApp();
    // Granted means start reading straight away, without asking for a restart.
    if (result['isDefault'] == true) {
      await syncInbox();
    }
    notifyListeners();
  }

  /// Which package Android currently considers its SMS app.
  String currentDefaultSms = '';

  /// Display names for senders, from this phone's contacts.
  ///
  /// Kept as a plain map and filled lazily: the contacts provider is a query per
  /// lookup, so only the addresses actually on screen are asked about.
  Map<String, String> contactNames = <String, String>{};

  String? contactNameFor(String address) => contactNames[address];

  /// Resolve names for the senders about to be drawn.
  Future<void> resolveContactNames(Iterable<String> addresses) async {
    final List<String> wanted = <String>[
      for (final String address in addresses.toSet())
        if (address.isNotEmpty && !contactNames.containsKey(address)) address,
    ];
    if (wanted.isEmpty) return;
    final Map<String, String> found = await _bridge.lookupContacts(wanted);
    if (found.isEmpty) return;
    contactNames = <String, String>{...contactNames, ...found};
    notifyListeners();
  }

  /// Open Android's Default apps screen directly.
  Future<bool> openDefaultAppsSettings() => _bridge.openDefaultAppsSettings();

  Future<void> refreshRoleReport() async {
    roleReport = await _bridge.smsRoleReport();
    currentDefaultSms = '${roleReport['currentDefaultSms'] ?? ''}';
    notifyListeners();
  }

  /// Pick up a compose request from a `sms:` intent, if the platform has one.
  Future<void> checkComposeIntent() async {
    final ({String to, String body})? pending = await _bridge.consumeComposeIntent();
    if (pending == null) return;
    pendingCompose = pending;
    notifyListeners();
  }

  /// Called by the shell once the compose screen has been opened.
  void clearComposeIntent() {
    pendingCompose = null;
  }

  /// A tapped message notification waiting for the shell to open its SMS.
  ({String sender, int date})? pendingOpen;

  void _onNotificationOpen(String sender, int date) {
    if (sender.trim().isEmpty) return;
    pendingOpen = (sender: sender, date: date);
    notifyListeners();
  }

  /// Cold-start notification tap, read from the launching activity.
  Future<void> checkNotificationOpen() async {
    final ({String sender, int date})? open =
        await _bridge.consumeOpenIntent();
    if (open == null || open.sender.trim().isEmpty) return;
    pendingOpen = open;
    notifyListeners();
  }

  /// A launcher shortcut waiting to be handled by the shell: `new_message`,
  /// `reminders` or `latest`.
  String? pendingShortcut;

  Future<void> checkShortcutIntent() async {
    final String? shortcut = await _bridge.consumeShortcutIntent();
    if (shortcut == null || shortcut.isEmpty) return;
    pendingShortcut = shortcut;
    notifyListeners();
  }

  void clearShortcutIntent() {
    pendingShortcut = null;
  }

  /// Called by the shell once the message screen has been opened.
  void clearOpenIntent() {
    pendingOpen = null;
  }

  /// Show the permission explainer instead of prompting on launch.
  void showPermissionGate() {
    if (phase == AppPhase.ready) return;
    phase = AppPhase.needsPermission;
    notifyListeners();
  }

  /// Ask for SMS permission, then read the inbox. Returns true when granted.
  Future<bool> requestPermissionAndSync() async {
    final PermissionStatus status = await Permission.sms.request();
    if (status.isPermanentlyDenied) {
      phase = AppPhase.permissionPermanentlyDenied;
      notifyListeners();
      return false;
    }
    if (!status.isGranted) {
      phase = AppPhase.permissionDenied;
      notifyListeners();
      return false;
    }
    phase = AppPhase.ready;
    notifyListeners();
    await syncInbox();
    return true;
  }

  /// Re-check permission without prompting, for resuming from the background.
  Future<void> resume() async {
    if (!isReady) return;
    await _loadNotifiedCodes();
    await checkComposeIntent();
    await checkNotificationOpen();
    await checkShortcutIntent();
    await refreshDefaultSmsApp();
    if (await Permission.sms.status.isGranted) {
      // Incremental only: a due full sweep is deferred so returning to the app
      // never makes the open tabs wait on a whole-mailbox read.
      await syncInbox(allowFull: false);
    }
    await refreshCounts();
    await syncScheduledSms();
    unawaited(runAutoBackupIfDue());
    // Coming back to the foreground: reload kept-alive tabs silently. A
    // notification action taken while the app was in the background (Mark as
    // read, reminder Done/Snooze) changed SQLite without telling the paused UI.
    dataVersion++;
    notifyListeners();
  }

  /// Sweep new messages from the device into the local store.
  ///
  /// Two sources, in this order: whatever `SmsReceiver` buffered while the app
  /// was running (so an OTP appears the second it lands), then the inbox itself
  /// from the newest local timestamp (so nothing buffered before the process
  /// started is missed). `ingest` keys on the platform id, so overlapping the two
  /// costs a lookup and never duplicates a row.
  /// Store a just-sent SMS locally so the owner's own message appears at once.
  ///
  /// Android's SmsManager sends the message; filing it in `content://sms/sent`
  /// is best-effort and fails when SMSGrid is not the default SMS app, and even
  /// when it succeeds the next inbox sync may be minutes away. Recording the row
  /// here makes the outgoing bubble show immediately in the conversation and as
  /// the newest inbox row. When the device sent-folder copy later arrives as
  /// `sent_<id>`, `Store.ingestMany` folds it into this local row instead of
  /// adding a duplicate.
  Future<void> recordSentMessage({
    required String to,
    required String body,
    int? at,
    String? externalId,
  }) async {
    if (!isReady) throw StateError('Store and rules are not loaded');
    final String address = to.trim();
    final int receivedAt = at ?? DateTime.now().millisecondsSinceEpoch;
    final List<UserRule> rules = await store.userRules();
    await store.ingest(
      externalId: externalId ?? 'local_sent_${DateTime.now().microsecondsSinceEpoch}',
      sender: address,
      body: body,
      receivedAt: receivedAt,
      direction: 'out',
      read: true,
      engine: engine,
      userRules: rules,
    );
    dataVersion++;
    await refreshCounts();
    notifyListeners();
  }

  /// [allowFull] false runs only the incremental sweep and defers a due full
  /// sweep a few seconds, so launch and resume never sit behind (or queue the
  /// UI's database reads behind) a whole-mailbox sweep.
  Future<void> syncInbox({
    bool full = false,
    bool allowFull = true,
    int limit = kFullSweepMaxMessages,
    int pageSize = kSweepPage,
  }) async {
    if (!isReady) await boot();
    if (busy) return;
    busy = true;
    notifyListeners();

    try {
      final List<UserRule> rules = await store.userRules();
      // Clear the receiver's buffer, but do not insert from it: those entries
      // carry a synthesised id, while the ContentResolver sweep below carries the
      // platform id. Ingesting both would store one physical SMS twice.
      await _bridge.drainPending();

      // A full sweep every so often, not only on first run: restored messages,
      // a clock change or a back-dated SMS all sit behind the incremental window.
      final bool sweepDue = full || await _fullSweepDue();
      final bool mustSweepEverything = full || (sweepDue && allowFull);
      if (sweepDue && !mustSweepEverything) _scheduleDeferredFullSweep();
      final int? mark = mustSweepEverything ? null : await store.deviceHighWaterMark();
      // Overlap by a minute. Device timestamps arrive out of order, and two SMS
      // can share a millisecond; `ingest` is keyed on the platform id, so
      // re-reading a handful costs one lookup each and never duplicates a row.
      final int? since = mark == null ? null : mark - 60000;

      // Read in pages. A single read capped at `limit` meant a mailbox larger
      // than the page could never report "read everything", so the once-a-day
      // full sweep never recorded itself and every launch and resume re-read and
      // re-checked all 3,000+ messages — the seconds-long loading screen on
      // every open. Paging walks the folder to its end so the sweep completes
      // and its 24-hour clock actually starts.
      final ({List<DeviceSms> rows, bool complete}) inboxRead = await _readPages(
        ({
          required int limit,
          int? since,
          int? beforeDate,
          String? beforeId,
        }) =>
            _bridge.readInbox(
              limit: limit,
              since: since,
              beforeDate: beforeDate,
              beforeId: beforeId,
            ),
        since: since,
        limit: limit,
        pageSize: pageSize,
      );
      final List<DeviceSms> fromInbox = inboxRead.rows;

      // The sent folder, read with the same window. A one-sided conversation —
      // the owner replying and getting no answer — used to look like the other
      // person talking to themselves, because only the inbox was ever read.
      //
      // `sent_` is a different prefix on purpose, not decoration: a device `_id`
      // is unique only within its own provider folder, so inbox row 42 and sent
      // row 42 are different messages. Sharing a prefix would let one overwrite
      // the other on the unique index and lose a message silently.
      //
      // A refusal here must not cost the inbox rows already read, and an older
      // native build has no such method at all, so a failure is simply "no
      // outbound this sweep".
      List<DeviceSms> fromOutbox = const <DeviceSms>[];
      try {
        fromOutbox = (await _readPages(
          ({
            required int limit,
            int? since,
            int? beforeDate,
            String? beforeId,
          }) =>
              _bridge.readOutbox(
                limit: limit,
                since: since,
                beforeDate: beforeDate,
                beforeId: beforeId,
              ),
          since: since,
          limit: limit,
          pageSize: pageSize,
        ))
            .rows;
      } catch (_) {
        // Permission is reported by the inbox read above; anything else here is
        // transient and the next sweep picks it up.
      }

      final List<SmsRecord> records = <SmsRecord>[
        for (final DeviceSms sms in fromInbox)
          SmsRecord(
            externalId: 'sms_${sms.id}',
            sender: sms.address,
            body: sms.body,
            receivedAt: sms.date,
            direction: 'in',
            read: sms.read,
            sim: sms.sim,
          ),
        for (final DeviceSms sms in fromOutbox)
          SmsRecord(
            externalId: 'sent_${sms.id}',
            sender: sms.address,
            body: sms.body,
            receivedAt: sms.date,
            direction: 'out',
            // The owner wrote it, so it was never unread. Taking the provider's
            // flag would count the owner's own words in the unread badge.
            read: true,
          ),
      ];
      // Short transactions, not one transaction for the whole batch. A first
      // full sweep on an inbox larger than the old 3,000 cap imports the older
      // messages for the first time; one transaction for all of them held the
      // database for tens of seconds and every screen's read (Money, Tracker,
      // Inbox) queued behind it — the spinner on every tab. Batches cap each
      // lock at a fraction of a second, persist progress if the app is closed
      // mid-sweep, and yield so queued UI reads run between batches.
      lastImported = 0;
      const int kIngestBatch = 100;
      for (int i = 0; i < records.length; i += kIngestBatch) {
        final int end = i + kIngestBatch > records.length ? records.length : i + kIngestBatch;
        lastImported += await store.ingestMany(
          records.sublist(i, end),
          engine: engine,
          userRules: rules,
        );
        if (end < records.length) await Future<void>.delayed(Duration.zero);
      }
      lastRemoved = 0;

      // A since-null sweep has done its job once it has read its window, even
      // when the phone holds older messages beyond that window: stamp the sweep
      // so the 24-hour throttle starts. Leaving it unstamped was what made every
      // launch re-run the full sweep. Reconcile only when the read walked the
      // ENTIRE inbox — reconciling against a window would retire everything
      // older than the window as if it had been deleted.
      if (since == null) {
        if (inboxRead.complete) {
          lastRemoved = await store.reconcileDeviceMessages(
            <String>{for (final DeviceSms sms in fromInbox) 'sms_${sms.id}'},
          );
        }
        await store.setSetting(_kFullSweepKey, '${DateTime.now().millisecondsSinceEpoch}');
      }

      synced = true;
      // Notifications are posted by the native receiver, which runs with the app
      // closed. Notifying here as well would double every alert.
      final int resolvedParcels = await store.resolveDeliveredParcels();
      // Any movement of the data — new rows, retired rows, a delivery reminder
      // settled — must refresh kept-alive tabs and rewrite their snapshots.
      if (lastImported > 0 || lastRemoved > 0 || resolvedParcels > 0) dataVersion++;
      await refreshCounts();
      try {
        deviceCount = await _bridge.countInbox();
      } catch (_) {
        deviceCount = localCount;
      }
      phase = AppPhase.ready;
      error = null;
      lastError = null;
      await scheduleReminders();
      await updateOtpWidget();
      // Arrival alerts are posted by the native receiver (Notifier.notifyArrival)
      // the moment the SMS lands; this sweep only parses and stores.
    } on SmsPermissionException catch (e) {
      phase = AppPhase.needsPermission;
      error = e.message;
    } catch (e) {
      // A failed sync is not a failed app: the database may be mid-upgrade, or a
      // provider may have refused the cursor. Keep whatever is already sorted on
      // screen and surface the failure as recoverable, rather than replacing the
      // whole UI with an error page.
      lastError = e.toString();
      if (!isReady) {
        phase = AppPhase.error;
        error = e.toString();
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Read one provider folder newest-first until it is exhausted, or until
  /// [limit] rows have been read when a non-zero [limit] caps the sweep.
  ///
  /// [complete] is true only when the provider was walked to its end; a capped
  /// or cursor-ignoring provider reports false so nothing reconciles against a
  /// partial view. Paging is keyset on `(date, _id)` so rows that share a
  /// timestamp cannot fall between two pages.
  Future<({List<DeviceSms> rows, bool complete})> _readPages(
    Future<List<DeviceSms>> Function({
      required int limit,
      int? since,
      int? beforeDate,
      String? beforeId,
    }) read, {
    int? since,
    int limit = 0,
    int pageSize = kSweepPage,
  }) async {
    final List<DeviceSms> rows = <DeviceSms>[];
    int? beforeDate;
    String? beforeId;
    while (true) {
      int want = pageSize;
      if (limit > 0) {
        final int left = limit - rows.length;
        if (left <= 0) return (rows: rows, complete: false);
        if (want > left) want = left;
      }
      final List<DeviceSms> page = await read(
        limit: want,
        since: since,
        beforeDate: beforeDate,
        beforeId: beforeId,
      );
      rows.addAll(page);
      if (page.length < want) return (rows: rows, complete: true);
      // An incremental read stops once the page has reached back past its
      // window; anything older than `since` is outside what it asked for.
      if (since != null && page.last.date <= since) return (rows: rows, complete: true);
      final DeviceSms last = page.last;
      if (beforeDate == last.date && beforeId == last.id) {
        // A provider that ignores the cursor: stop rather than loop forever.
        return (rows: rows, complete: false);
      }
      beforeDate = last.date;
      beforeId = last.id;
      if (limit > 0 && rows.length >= limit) return (rows: rows, complete: false);
    }
  }

  /// A due full sweep runs a few seconds after launch/resume, never in front of
  /// the first taps.
  void _scheduleDeferredFullSweep() {
    if (_disposed || _deferredFullSweep != null) return;
    _deferredFullSweep = Timer(const Duration(seconds: 8), () {
      _deferredFullSweep = null;
      if (_disposed) return;
      // A sweep already in flight: retry shortly rather than dropping today's
      // full sweep for this session.
      if (busy) {
        _scheduleDeferredFullSweep();
        return;
      }
      unawaited(syncInbox());
    });
  }

  Future<bool> _fullSweepDue() async {
    final String? raw = await store.getSetting(_kFullSweepKey);
    final int? last = int.tryParse(raw ?? '');
    if (last == null) return true;
    return DateTime.now().millisecondsSinceEpoch - last > kFullSweepEvery.inMilliseconds;
  }

  /// Delete just the seeded demo rows.
  Future<int> removeDemoData() async {
    final int removed = await store.removeDemoData();
    if (removed > 0) {
      await onDataReplaced();
    } else {
      await refreshCounts();
      _safeNotify();
    }
    return removed;
  }

  /// Re-run the classifier over everything the user has not personally
  /// corrected, so editing a rule takes effect on the messages already stored.
  ///
  /// A user correction writes `confidence = 1.0`, which is the marker that a
  /// human decided this one; everything else is fair game for a re-sort.
  Future<int> reclassifyAll() async {
    final List<UserRule> rules = await store.userRules();
    final List<Map<String, Object?>> rows = await store.db.query(
      'messages',
      columns: <String>['id', 'sender', 'body', 'category', 'thread_id'],
      where: 'confidence < 1.0 AND deleted = 0',
    );
    int changed = 0;
    await store.db.transaction((txn) async {
      for (final Map<String, Object?> row in rows) {
        final Classification verdict = engine.classify(
          row['sender'] as String? ?? '',
          row['body'] as String? ?? '',
          userRules: rules,
        );
        if (verdict.category == row['category']) continue;
        await txn.update(
          'messages',
          <String, Object?>{'category': verdict.category, 'confidence': verdict.confidence},
          where: 'id = ?',
          whereArgs: <Object?>[row['id']],
        );
        changed++;
      }
    });
    if (changed > 0) {
      // Categories feed Money's breakdowns and the inbox chips alike: bump the
      // version so kept-alive tabs reload and their snapshots are rewritten.
      dataVersion++;
      await refreshCounts();
      _safeNotify();
    }
    return changed;
  }

  /// Load the bundled demo inbox, for a phone with no SMS or a cautious user who
  /// wants to see what the app does before granting permission.
  Future<void> loadDemoMessages() async {
    busy = true;
    notifyListeners();
    try {
      final dynamic decoded = jsonDecode(await rootBundle.loadString('assets/seed.json'));
      final List<dynamic> rows = decoded is List
          ? decoded
          : (decoded as Map<String, dynamic>)['messages'] as List<dynamic>;
      final List<UserRule> rules = await store.userRules();

      for (int index = 0; index < rows.length; index++) {
        final dynamic item = rows[index];
        final Map<String, dynamic> m = item as Map<String, dynamic>;
        final String sender = (m['sender'] ?? '') as String;
        final String body = (m['body'] ?? '') as String;
        if (sender.isEmpty || body.isEmpty) continue;
        final int receivedAt = _parseIso(m['received_at'] as String?);
        await store.ingest(
          externalId: 'demo_${sender}_${receivedAt}_${body.hashCode}',
          sender: sender,
          body: body,
          receivedAt: receivedAt,
          // A demo inbox where all 86 rows scream "unread" is not a demo of
          // anything; most of it is read, with a few left to look at.
          read: index % 6 != 0,
          engine: engine,
          userRules: rules,
        );
      }
      synced = true;
      await store.resolveDeliveredParcels();
      await refreshCounts();
      phase = AppPhase.ready;
      error = null;
      lastError = null;
      await _wipeUiCache();
      dataVersion++;
      await scheduleReminders();
    } catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  int _parseIso(String? iso) {
    if (iso == null) return DateTime.now().millisecondsSinceEpoch;
    return DateTime.tryParse(iso)?.millisecondsSinceEpoch ??
        DateTime.now().millisecondsSinceEpoch;
  }

  /// Poll the native SMS buffer while the app is in the foreground.
  ///
  /// A full background isolate is the proper fix for "message arrived while the
  /// app was closed", and the next sync covers that case. This covers the case
  /// that actually annoys people: an OTP lands while the app is open and the
  /// screen sits there stale. Draining is a cheap channel call, so six seconds is
  /// imperceptible and costs nothing.
  void startWatching() {
    _watchTimer ??= Timer.periodic(const Duration(seconds: 6), (_) => drainPending());
  }

  void stopWatching() {
    _watchTimer?.cancel();
    _watchTimer = null;
  }

  /// Ingest messages the native receiver buffered.
  ///
  /// The arrivals are written directly rather than used as a hint to run a sweep.
  /// A receiver fires before the system SMS app has necessarily written the row
  /// into the provider, and draining clears the native buffer — so treating it as
  /// a mere signal could discard a message the sweep then fails to find.
  Future<void> drainPending() async {
    if (!isReady || busy) return;
    final List<DeviceSms> arrivals = await _bridge.drainPending();
    if (arrivals.isEmpty) return;
    final int before = await store.messageCount();
    final List<UserRule> arrivalRules = await store.userRules();
    lastImported = await store.ingestMany(
      <SmsRecord>[
        for (final DeviceSms sms in arrivals)
          SmsRecord(
            externalId: sms.direction == 'out'
                ? sms.id
                : 'sms_${sms.id}',
            sender: sms.address,
            body: sms.body,
            receivedAt: sms.date,
            direction: sms.direction,
            read: sms.read,
            sim: sms.sim,
          ),
      ],
      engine: engine,
      userRules: arrivalRules,
    );
    final int after = await store.messageCount();
    if (after != before) {
      // Tell the inbox to refresh; without this the list sat stale until the user
      // pulled it by hand, which is the complaint this whole timer exists for.
      dataVersion++;
    }
    await refreshCounts();
    await scheduleReminders();
    await updateOtpWidget();
    // No notification here: the native receiver already posted the alert the
    // instant the SMS arrived (Notifier.notifyArrival). Posting again from the
    // drain doubled every card or arrived too late to matter.
    notifyListeners();
  }

  /// Refresh the shell and alarms after an SMS import wrote new rows.
  Future<void> onMessagesImported() async {
    dataVersion++;
    await refreshCounts();
    await scheduleReminders();
    await updateOtpWidget();
    notifyListeners();
  }

  Future<void> refreshCounts() async {
    localCount = await store.messageCount();
    unreadCount = await store.unreadCount();
    _safeNotify();
  }

  Future<void> refresh() => refreshCounts();

  /// Push the pending reminders to the platform alarm scheduler.
  Future<void> scheduleReminders() async {
    if (!notificationsEnabled || !reminderNotificationsEnabled) return;
    // A monthly reminder completed since the last pass spawns its next
    // occurrence here, so the new date is armed with the rest.
    final int spawned = await store.advanceRecurringReminders();
    if (spawned > 0) {
      dataVersion++;
      _safeNotify();
    }
    // Android 13+ needs an explicit grant before a notification can be posted.
    // Asked for at the moment it becomes meaningful, not on first launch.
    await _ensureNotificationPermission();
    final List<Map<String, Object?>> rows = await store.schedulableReminders();
    final List<ReminderAlarm> alarms = <ReminderAlarm>[];
    for (final Map<String, Object?> r in rows) {
      final int? at = (r['notify_at'] as num?)?.toInt();
      if (at == null) continue;
      final String title = (r['title'] as String?) ?? 'Reminder';
      final String? due = r['due_at'] == null ? null : _formatDue((r['due_at'] as num).toInt());
      alarms.add(ReminderAlarm(
        id: (r['id'] as num).toInt(),
        atMs: at,
        title: title,
        body: reminderNotificationBody(
          r,
          dueText: due == null ? '' : 'Due $due',
        ),
      ));
    }
    await _notifications.sync(alarms);
  }

  Future<void> _ensureNotificationPermission() async {
    try {
      final PermissionStatus status = await Permission.notification.status;
      if (status.isDenied) await Permission.notification.request();
    } on MissingPluginException {
      // No platform channels (tests, desktop).
    }
  }

  String _formatDue(int epochMs) {
    // Ticket/statement times are IST wall times; format them on the IST clock on
    // every device so a 13:00 train never rings as 07:30 on a UTC phone.
    final DateTime d =
        DateTime.fromMillisecondsSinceEpoch(epochMs + 330 * 60000, isUtc: true);
    const List<String> months = <String>[
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final String hour = (d.hour % 12 == 0 ? 12 : d.hour % 12).toString();
    final String minute = d.minute.toString().padLeft(2, '0');
    return '${d.day} ${months[d.month - 1]}, $hour:$minute ${d.hour < 12 ? 'am' : 'pm'}';
  }

  @override
  void dispose() {
    _disposed = true;
    _deferredFullSweep?.cancel();
    _deferredFullSweep = null;
    stopWatching();
    unawaited(_store?.close());
    super.dispose();
  }
}
