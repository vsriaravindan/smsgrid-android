/// Settings, including the sorting-rule console.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart' show openAppSettings;

import '../app_state.dart';
import '../core/role_outcome.dart';
import '../core/rules.dart' as core;
import '../data/sms_bridge.dart';
import 'about_screen.dart';
import 'backup_screen.dart';
import 'cleanup_screen.dart';
import 'design.dart';
import 'format.dart';
import 'messages_export_screen.dart';
import 'offers_screen.dart';
import 'quick_replies_screen.dart';
import 'scheduled_sms_screen.dart';
import 'senders_screen.dart';
import 'shell.dart';

/// The one-line footer that tells the owner which build they are running.
///
/// Kept as a pure function so the version test can check the string without
/// mounting a screen. [version] is null when the platform has not answered yet,
/// and the footer then prints no number at all: a wrong version is worse than no
/// version, which is exactly what the hardcoded "1.1.0" did on a 1.6.0 build.
///
/// The line used to describe the app as a rebuild of Microsoft SMS Organizer and
/// name that product's retirement date. The owner asked for that removed: this
/// is its own app, and a footer is not the place to define it by another's name.
String buildVersionFooter(String? version) {
  final String label =
      (version == null || version.isEmpty) ? 'SMSGrid' : 'SMSGrid $version';
  return '$label · MIT licensed.';
}

/// The last line in Settings, under the build footer: who made this.
///
/// A constant rather than a literal in the widget so it is one place to change
/// and one place to test. It sits at the very end of the screen on purpose —
/// the owner asked for it there, and the build line above it is what people
/// read when they are looking for their version.
const String kMadeByLine = 'Made by Sri Aravindan.';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, required this.state});

  final AppState state;

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  List<Map<String, Object?>> _rules = <Map<String, Object?>>[];

  final TextEditingController _pattern = TextEditingController();
  final TextEditingController _weight = TextEditingController(text: '9');
  final TextEditingController _signature = TextEditingController();
  final TextEditingController _testSender = TextEditingController(text: 'VM-HDFCBANK');
  final TextEditingController _testBody = TextEditingController(
    text: 'Rs 1,250.00 debited from A/c XX4321. Avl Bal INR 12,345.67.',
  );
  String _kind = 'sender';
  String _category = 'transaction';
  core.Classification? _testResult;
  bool _showRules = false;

  /// The version this build actually has, read from the platform.
  ///
  /// Null while loading and if the platform cannot answer — the footer then
  /// drops the number rather than printing a literal that goes stale the next
  /// time somebody bumps `pubspec.yaml`. It used to be hardcoded "1.1.0" on a
  /// 1.6.0 build, so the one screen the owner checks to find their version lied.
  String? _appVersion;

  /// How many senders are blocked, muted or archived, shown on the Senders row.
  int? _senderFlagCount;

  /// The next three armed alarms, and whether they may be exact.
  List<Map<String, Object?>> _alarms = <Map<String, Object?>>[];
  bool? _exactAlarms;
  bool? _batteryExempt;

  @override
  void initState() {
    super.initState();
    _signature.text = widget.state.messageSignature;
    _loadRules();
    _loadVersion();
    _loadBlockedCount();
    _loadAlarms();
    _loadBattery();
  }

  Future<void> _loadBattery() async {
    final bool? exempt = await widget.state.bridge.isIgnoringBatteryOptimizations();
    if (!mounted) return;
    setState(() => _batteryExempt = exempt);
  }

  Future<void> _open(Widget screen) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (BuildContext _) => screen),
    );
    if (!mounted) return;
    setState(() {});
    await _loadBattery();
  }

  Future<void> _loadBlockedCount() async {
    final List<Map<String, Object?>> rows = await widget.state.store.sendersWithFlags();
    if (!mounted) return;
    setState(() => _senderFlagCount = rows.length);
  }

  Future<void> _openBlockedSenders() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => SendersScreen(state: widget.state),
      ),
    );
    await _loadBlockedCount();
  }

  String _backupSubtitle() {
    final int? age = widget.state.backupAgeDays;
    if (age == null) {
      return 'Never backed up. One encrypted file is your only copy if this phone is lost.';
    }
    if (age <= 0) {
      return 'Last backup: today. One encrypted .sgrid file you chose where to save.';
    }
    final String ago = '$age ${age == 1 ? 'day' : 'days'} ago';
    if (age >= 14) {
      return 'Last backup: $ago — time for a fresh one.';
    }
    return 'Last backup: $ago. One encrypted .sgrid file you chose where to save.';
  }

  Future<void> _exportCsv() async {
    try {
      final String csv = await widget.state.store.transactionsCsv();
      final DateTime d = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final String name =
          'smsgrid-transactions-${d.year}${two(d.month)}${two(d.day)}.csv';
      final String? saved = await widget.state.bridge.saveFile(
        name,
        Uint8List.fromList(utf8.encode(csv)),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            saved == null
                ? 'Cancelled. No file was written.'
                : 'Saved $saved',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not export: $e')),
      );
    }
  }

  Future<void> _openMessagesTransfer() async {
    final SmsBridge bridge = widget.state.bridge;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => MessagesExportScreen(
          state: widget.state,
          writer: bridge.saveFile,
          reader: bridge.openFile,
        ),
      ),
    );
  }

  Future<void> _openBackup() async {
    // The real transport is passed in here rather than reached for inside the
    // screen: the screen stays constructible without a platform channel (its tests
    // do exactly that, with fakes), and the one place that knows Settings has an
    // AppState is the one place that supplies the bridge.
    final SmsBridge bridge = widget.state.bridge;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext _) => BackupScreen(
          state: widget.state,
          writer: bridge.saveFile,
          reader: bridge.openFile,
        ),
      ),
    );
  }

  /// The alarms that are actually armed, and whether they can be exact.
  ///
  /// The list is the app showing its work. A reminder the owner believes in and an
  /// alarm that was never armed look identical from the Due screen, and when
  /// SCHEDULE_EXACT_ALARM is revoked the app keeps promising a notification it
  /// cannot deliver on time. Reading the real notify_at values back here means a
  /// silent failure becomes a visible one, before the bill is late.
  Future<void> _loadAlarms() async {
    final List<Map<String, Object?>> rows = await widget.state.store.nextAlarms(limit: 3);
    final bool? exact = await widget.state.exactAlarmsAllowed();
    if (!mounted) return;
    setState(() {
      _alarms = rows;
      _exactAlarms = exact;
    });
  }

  String _alarmLine(Map<String, Object?> row) {
    final int at = ((row['notify_at'] as num?) ?? 0).toInt();
    final DateTime t = DateTime.fromMillisecondsSinceEpoch(at);
    final String hh = t.hour.toString().padLeft(2, '0');
    final String mm = t.minute.toString().padLeft(2, '0');
    final String when = '${dayLabel(at)} · $hh:$mm';
    final String title = '${row['title'] ?? 'Reminder'}';
    return '$when — $title';
  }

  Future<void> _loadVersion() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      final String version = info.version.trim();
      if (version.isEmpty) return;
      setState(() => _appVersion = version);
    } catch (error) {
      // A build where the platform channel is absent (tests, a stripped host)
      // shows the footer without a number; it must never crash Settings.
      debugPrint('version unavailable: $error');
    }
  }

  @override
  void dispose() {
    _pattern.dispose();
    _weight.dispose();
    _signature.dispose();
    _testSender.dispose();
    _testBody.dispose();
    super.dispose();
  }

  Future<void> _loadRules() async {
    final List<Map<String, Object?>> rows = await widget.state.store.userRuleRows();
    if (!mounted) return;
    setState(() => _rules = rows);
  }

  Future<void> _addRule() async {
    final String pattern = _pattern.text.trim();
    if (pattern.isEmpty) return;
    try {
      RegExp(pattern);
    } on FormatException {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That is not a valid regular expression')),
      );
      return;
    }
    await widget.state.store.addUserRule(core.UserRule(
      kind: _kind,
      pattern: pattern,
      category: _category,
      weight: double.tryParse(_weight.text.trim()),
    ));
    _pattern.clear();
    await _loadRules();
    final int resorted = await widget.state.reclassifyAll();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Rule saved · $resorted messages re-sorted')),
    );
  }

  void _runTest() {
    setState(() {
      _testResult = widget.state.engine.classify(
        _testSender.text,
        _testBody.text,
        userRules: <core.UserRule>[
          for (final Map<String, Object?> row in _rules)
            if (core.UserRule.fromMap(row) != null) core.UserRule.fromMap(row)!,
        ],
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final AppState state = widget.state;

    return PageFrame(
      child: Column(
        children: <Widget>[
          const ScreenHeader(title: 'Settings', caption: 'Everything stays on this phone'),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
              children: <Widget>[
                const SectionHeader(title: 'Appearance'),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text('Theme', style: Typo.body(skin.textDim, size: 12.5)),
                      const SizedBox(height: 10),
                      Row(
                        children: <Widget>[
                          for (final AppThemeMode mode in AppThemeMode.values)
                            Padding(
                              padding: const EdgeInsets.only(right: 7),
                              child: FilterPill(
                                label: switch (mode) {
                                  AppThemeMode.system => 'System',
                                  AppThemeMode.light => 'Light',
                                  AppThemeMode.dark => 'Dark',
                                },
                                selected: state.themeMode == mode,
                                onTap: () => state.setThemeMode(mode),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: Text('Text size',
                                style: Typo.body(skin.textDim, size: 12.5)),
                          ),
                          for (final (double scale, String label) in <(double, String)>[
                            (0.9, 'Small'),
                            (1.0, 'Default'),
                            (1.15, 'Large'),
                          ])
                            Padding(
                              padding: const EdgeInsets.only(left: 6),
                              child: FilterPill(
                                label: label,
                                selected: (state.fontScale - scale).abs() < 0.03,
                                onTap: () => state.setFontScale(scale),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: state.use24Hour,
                        onChanged: state.setUse24Hour,
                        activeTrackColor: skin.accent,
                        title: Text('24-hour time',
                            style: Typo.body(skin.text, size: 12.5)),
                        subtitle: Text(
                          'Show 21:50 instead of 9:50 PM across the app.',
                          style: Typo.body(skin.textFaint, size: 11),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: SwitchListTile(
                    value: state.jioBannerEnabled,
                    onChanged: state.setJioBannerEnabled,
                    activeThumbColor:
                        skin.dark ? const Color(0xFF04131A) : Colors.white,
                    activeTrackColor: skin.accent,
                    secondary: Icon(Icons.signal_cellular_alt_rounded,
                        size: 18, color: skin.textDim),
                    title: Text('Jio Daily Data banner',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      'Show the Jio data strip at the top of the inbox. Turning '
                      'it off only hides the strip — messages and history remain.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                    ),
                  ),
                ),
                const SizedBox(height: 18),
                const SectionHeader(
                  title: 'Messages',
                  caption: 'Whether SMSGrid is your phone\'s SMS app.',
                ),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            state.isDefaultSmsApp
                                ? Icons.check_circle_rounded
                                : Icons.info_outline_rounded,
                            size: 18,
                            color: state.isDefaultSmsApp ? skin.positive : skin.warning,
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Text(
                              state.isDefaultSmsApp
                                  ? 'SMSGrid is your default SMS app'
                                  : 'SMSGrid is not your default SMS app',
                              style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        state.isDefaultSmsApp
                            ? 'New messages arrive here directly, and SMSGrid sends '
                              'and stores them.'
                            : 'SMSGrid asks on launch, like any SMS app. If the '
                              'Android dialog did not appear, open Default apps and '
                              'pick SMSGrid by hand — and if SMSGrid is not in that '
                              'list at all, the install is damaged and needs '
                              'reinstalling.',
                        style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                      ),
                      if (!state.isDefaultSmsApp) ...<Widget>[
                        const SizedBox(height: 10),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 8),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(10),
                            color: skin.warning.withValues(alpha: 0.08),
                            border: Border.all(
                                color: skin.warning.withValues(alpha: 0.25)),
                          ),
                          child: Text(
                            'MMS is not supported: as the default SMS app, incoming '
                            'picture messages are not saved. Keep your current app if '
                            'you receive them.',
                            style: Typo.body(skin.textDim, size: 11.5, height: 1.4),
                          ),
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton(
                            onPressed: () async {
                              // Straight to Android's own role dialog: the MMS
                              // warning is already on screen directly above this
                              // button, so a second in-app confirmation in front
                              // of the system chooser was just another tap.
                              final String outcome =
                                  await state.requestDefaultSmsApp();
                              if (!context.mounted) return;
                              // Say what happened, in the words the phone's own
                              // checklist justifies. A button that reports
                              // nothing is indistinguishable from one that does
                              // nothing, and this one cannot be tested on a
                              // device from here.
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    roleOutcomeMessage(
                                      outcome: outcome,
                                      isDefault: state.isDefaultSmsApp,
                                      currentDefault: state.currentDefaultSms,
                                      report: state.roleReport,
                                    ),
                                  ),
                                  duration: const Duration(seconds: 8),
                                ),
                              );
                            },
                            child: const Text('Set as default SMS app'),
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (state.currentDefaultSms.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text(
                              'Android currently uses: ${prettySmsPackage(state.currentDefaultSms)}',
                              style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                            ),
                          ),
                        // The snackbar is gone in eight seconds; the owner
                        // reports what the app says, so the last attempt has to
                        // stay on screen until the role actually changes.
                        if (state.lastRoleOutcome.isNotEmpty) ...<Widget>[
                          Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(
                                horizontal: 9, vertical: 7),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(9),
                              color: skin.warning.withValues(alpha: 0.08),
                              border: Border.all(
                                  color: skin.warning.withValues(alpha: 0.22)),
                            ),
                            child: Text(
                              roleAttemptLine(
                                outcome: state.lastRoleOutcome,
                                isDefault: state.isDefaultSmsApp,
                                currentDefault: state.currentDefaultSms,
                                report: state.roleReport,
                              ),
                              style: Typo.code(skin.textDim, size: 10.5, weight: FontWeight.w400),
                            ),
                          ),
                        ],
                        // A direct route into Android's own screen. Some OEM skins
                        // swallow the role prompt entirely; this is the path they
                        // cannot intercept.
                        OutlinedButton.icon(
                          onPressed: () async {
                            final bool ok = await state.openDefaultAppsSettings();
                            if (!context.mounted) return;
                            if (!ok) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Could not open Settings. Go to Apps → Default '
                                    'apps → SMS app by hand.',
                                  ),
                                ),
                              );
                            }
                          },
                          icon: const Icon(Icons.settings_rounded, size: 15),
                          label: const Text('Open Android Default apps'),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(double.infinity, 42),
                          ),
                        ),
                        if (state.roleReport.isNotEmpty) ...<Widget>[
                          const SizedBox(height: 10),
                          _RoleChecklist(state: state, skin: skin),
                        ],
                      ],
                      const SizedBox(height: 10),
                      Text(
                        'Message alerts are posted by Android even when SMSGrid is '
                        'closed. Bill reminders are separate, below.',
                        style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                      ),
                    ],
                  ),
                ),
                if (state.isDefaultSmsApp && state.otherSmsApps.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 10),
                  Glass(
                    padding: const EdgeInsets.all(14),
                    borderColor: skin.warning.withValues(alpha: 0.35),
                    glow: skin.warning,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Icon(Icons.notifications_active_outlined,
                                size: 18, color: skin.warning),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Text(
                                'Another SMS app can still alert',
                                style: Typo.body(skin.text, size: 13.5,
                                    weight: FontWeight.w500),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          'Android sends every new-message broadcast to all apps with '
                          'SMS permission, even when SMSGrid is the default. '
                          '${state.otherSmsApps.map((Map<String, String> a) => a['label'] ?? '').where((String l) => l.isNotEmpty).join(', ')} '
                          'can still post a duplicate notification — turn its alerts off '
                          'to keep SMSGrid as the only one.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.45),
                        ),
                        for (final Map<String, String> app in state.otherSmsApps) ...<Widget>[
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: () async {
                              final bool ok = await state.openAppNotificationSettings(
                                app['package'] ?? '',
                              );
                              if (!context.mounted || ok) return;
                              final String label = app['label'] ?? 'that app';
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    'Could not open settings for $label. Open Android '
                                    'Settings → Apps → $label → Notifications by hand.',
                                  ),
                                ),
                              );
                            },
                            icon: const Icon(Icons.notifications_off_outlined, size: 15),
                            label: Text('Turn off ${app['label'] ?? 'other app'} alerts'),
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(double.infinity, 40),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                const SectionHeader(
                  title: 'Sending',
                  caption: 'Signature, quick replies and messages queued for later.',
                ),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text('Message signature',
                          style: Typo.body(skin.text, size: 13,
                              weight: FontWeight.w500)),
                      const SizedBox(height: 8),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: TextField(
                              controller: _signature,
                              maxLength: 80,
                              style: Typo.body(skin.text, size: 13),
                              decoration: const InputDecoration(
                                hintText: 'e.g. — Sri',
                                isDense: true,
                                counterText: '',
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: () async {
                              await state.setMessageSignature(_signature.text);
                              if (!context.mounted) return;
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('Signature saved')),
                              );
                            },
                            child: const Text('Save'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Appended to outgoing messages from Compose and reply boxes.',
                        style: Typo.body(skin.textFaint, size: 11, height: 1.4),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: Column(
                    children: <Widget>[
                      ListTile(
                        onTap: () => _open(QuickRepliesScreen(state: state)),
                        leading: Icon(Icons.quickreply_outlined,
                            size: 18, color: skin.textDim),
                        title: Text('Quick replies',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          '${state.quickReplies.length} saved · offered in chats, Compose and notification replies.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                      ListTile(
                        onTap: () => _open(ScheduledSmsScreen(state: state)),
                        leading: Icon(Icons.schedule_send_outlined,
                            size: 18, color: skin.textDim),
                        title: Text('Scheduled messages',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Messages waiting to send later. Cancel one any time.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                      ListTile(
                        onTap: () => _open(OffersScreen(state: state)),
                        leading: Icon(Icons.local_offer_outlined,
                            size: 18, color: skin.textDim),
                        title: Text('Offers & coupon codes',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Coupon codes found in promotional SMS, parsed on this phone.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                const SectionHeader(
                  title: 'Privacy',
                  caption: 'Keep balances out of sight until you prove it is you.',
                ),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: SwitchListTile(
                    value: state.biometricLock,
                    onChanged: state.biometricsAvailable
                        ? (bool v) => state.setBiometricLock(v)
                        : null,
                    activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                    activeTrackColor: skin.accent,
                    secondary: Icon(Icons.fingerprint_rounded,
                        size: 18, color: skin.textDim),
                    title: Text('Require fingerprint for balances',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      state.biometricsAvailable
                          ? 'Account balances stay hidden until you unlock. Amounts '
                              'and totals still show, so the app stays usable.'
                          : 'No fingerprint is enrolled on this device, so this is '
                              'unavailable.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: SwitchListTile(
                    value: state.hideNumbers,
                    onChanged: state.setHideNumbers,
                    activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                    activeTrackColor: skin.accent,
                    secondary: Icon(
                      state.hideNumbers
                          ? Icons.visibility_off_rounded
                          : Icons.visibility_rounded,
                      size: 18,
                      color: skin.textDim,
                    ),
                    title: Text('Hide all figures',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      'Masks every amount, balance and total across the app. Turn '
                      'it off to show them again; the eye button on Money and '
                      'Tracker toggles the same switch.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // Blocking is a one-way door unless something lists what you
                // blocked. The count is on the row so "did I block anyone?" is
                // answerable without opening the screen.
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: ListTile(
                    onTap: () => _openBlockedSenders(),
                    leading: Icon(Icons.block_rounded, size: 18, color: skin.textDim),
                    title: Text('Blocked senders',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      (_senderFlagCount ?? 0) == 0
                          ? 'Nobody blocked. A sender you block stops appearing and stops notifying.'
                          : 'Unblocking puts their messages back and stops treating them as spam.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          _senderFlagCount == null ? '—' : '$_senderFlagCount',
                          style: Typo.num(skin.textDim, size: 13,
                              weight: FontWeight.w600),
                        ),
                        const SizedBox(width: 2),
                        Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                // The app has no recovery path at all except this file. The row
                // says so in one line rather than making the owner guess whether
                // their passbook survives a lost phone.
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: ListTile(
                    onTap: _openBackup,
                    leading: Icon(Icons.shield_outlined, size: 18, color: skin.textDim),
                    title: Text('Back up and restore',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      _backupSubtitle(),
                      style: Typo.body(
                        (state.backupAgeDays == null ||
                                (state.backupAgeDays ?? 0) >= 14)
                            ? skin.danger
                            : skin.textFaint,
                        size: 11.5,
                        height: 1.4,
                      ),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded,
                        size: 18, color: skin.textFaint),
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: ListTile(
                    onTap: _openMessagesTransfer,
                    leading: Icon(Icons.import_export_rounded,
                        size: 18, color: skin.textDim),
                    title: Text('Export & import messages',
                        style: Typo.body(skin.text, size: 13.5,
                            weight: FontWeight.w500)),
                    subtitle: Text(
                      'All SMS as restorable JSON or CSV; imports SMSGrid files '
                      'and SMS Backup & Restore XML.',
                      style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                    ),
                    trailing: Icon(Icons.chevron_right_rounded,
                        size: 18, color: skin.textFaint),
                  ),
                ),
                const SizedBox(height: 18),
                const SectionHeader(
                  title: 'Notifications',
                  caption: 'Per-type switches, mirrored natively for closed-app alerts.',
                ),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: Column(
                    children: <Widget>[
                      SwitchListTile(
                        value: state.notificationsEnabled,
                        onChanged: (bool value) => state.setNotificationsEnabled(value),
                        activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                        activeTrackColor: skin.accent,
                        title: Text('Notifications',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text(
                          'Master switch for every SMSGrid alert.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                      SwitchListTile(
                        value: state.otpNotificationsEnabled,
                        onChanged: state.notificationsEnabled
                            ? (bool v) => state.setOtpNotificationsEnabled(v)
                            : null,
                        activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                        activeTrackColor: skin.accent,
                        title: Text('One-time codes',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text(
                          'Code card with Copy code and the real expiry.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                      SwitchListTile(
                        value: state.reminderNotificationsEnabled,
                        onChanged: state.notificationsEnabled
                            ? (bool v) => state.setReminderNotificationsEnabled(v)
                            : null,
                        activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                        activeTrackColor: skin.accent,
                        title: Text('Bill & trip reminders',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text(
                          'Alarms for bills, tickets, parcels and custom reminders.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                      SwitchListTile(
                        value: state.backupNotificationsEnabled,
                        onChanged: state.notificationsEnabled
                            ? (bool v) => state.setBackupNotificationsEnabled(v)
                            : null,
                        activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                        activeTrackColor: skin.accent,
                        title: Text('Backup reminder',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text(
                          'A nudge after two weeks without an encrypted backup.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                      SwitchListTile(
                        value: state.hideNotificationContent,
                        onChanged: state.setHideNotificationContent,
                        activeThumbColor: skin.dark ? const Color(0xFF04131A) : Colors.white,
                        activeTrackColor: skin.accent,
                        title: Text('Hide content on lock screen',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text(
                          'Notifications only say that something arrived; open SMSGrid to read it.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                      ListTile(
                        leading: Icon(Icons.tune_rounded, size: 18, color: skin.textDim),
                        title: Text('Android channel settings',
                            style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w500)),
                        subtitle: Text('Ringtone, vibration and importance per channel.',
                            style: Typo.body(skin.textFaint, size: 11.5, height: 1.4)),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                        onTap: () => state.bridge
                            .openNotificationChannelSettings('smsgrid_messages'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                const SectionHeader(title: 'Reminder alarms'),
                const SizedBox(height: 10),
                // The alarms list, so a reminder that will not ring is visible
                // before it fails rather than after.
                Glass(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(Icons.alarm_rounded, size: 16, color: skin.textDim),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              _alarms.isEmpty
                                  ? 'No alarms armed'
                                  : '${_alarms.length} ${_alarms.length == 1 ? 'alarm' : 'alarms'} armed',
                              style: Typo.body(skin.text, size: 12.5,
                                  weight: FontWeight.w600),
                            ),
                          ),
                          if (_exactAlarms == false)
                            Text('late',
                                style: Typo.body(skin.warning, size: 10.5)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      if (_alarms.isEmpty)
                        Text(
                          'A reminder arms an alarm when it is stored. Nothing is '
                          'waiting to ring, so nothing here will wake you.',
                          style: Typo.body(skin.textFaint, size: 11, height: 1.45),
                        )
                      else
                        for (final Map<String, Object?> a in _alarms)
                          Padding(
                            padding: const EdgeInsets.only(top: 3),
                            child: Text(
                              _alarmLine(a),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Typo.body(skin.textDim, size: 11, height: 1.4),
                            ),
                          ),
                      if (_exactAlarms == false) ...<Widget>[
                        const SizedBox(height: 8),
                        Text(
                          'This phone is not allowing exact alarms, so these may '
                          'arrive late. Allow "Alarms & reminders" for SMSGrid in '
                          'the system settings.',
                          style: Typo.body(skin.warning, size: 10.5, height: 1.45),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(Icons.battery_saver_outlined, size: 17, color: skin.textDim),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text('Reliable background delivery',
                                style: Typo.body(skin.text, size: 12.5,
                                    weight: FontWeight.w600)),
                          ),
                          Text(
                            _batteryExempt == true
                                ? 'Allowed'
                                : _batteryExempt == false
                                    ? 'Restricted'
                                    : '—',
                            style: Typo.body(
                              _batteryExempt == true ? skin.positive : skin.warning,
                              size: 10.5,
                              weight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Reminders and incoming SMS arrive on time when Android is not '
                        'freezing SMSGrid in the background. Allow battery optimisation '
                        'and autostart if your phone offers it.',
                        style: Typo.body(skin.textFaint, size: 11, height: 1.45),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                await state.bridge.requestIgnoreBatteryOptimization();
                                await _loadBattery();
                              },
                              icon: const Icon(Icons.battery_charging_full_rounded, size: 15),
                              label: const Text('Battery optimisation'),
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(0, 38),
                                textStyle: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: openAppSettings,
                              icon: const Icon(Icons.settings_rounded, size: 15),
                              label: const Text('Autostart & app info'),
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(0, 38),
                                textStyle: const TextStyle(fontSize: 11.5),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 18),
                const SectionHeader(title: 'Your data'),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: StatTile(
                              value: '${state.localCount}',
                              label: 'sorted here',
                              icon: Icons.sd_storage_rounded,
                            ),
                          ),
                          Expanded(
                            child: StatTile(
                              value: '${state.deviceCount}',
                              label: 'in device inbox',
                              color: skin.textDim,
                              icon: Icons.smartphone_rounded,
                            ),
                          ),
                          Expanded(
                            child: StatTile(
                              value: '${state.unreadCount}',
                              label: 'unread',
                              color: skin.accent2,
                              icon: Icons.mark_email_unread_rounded,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          onPressed: () async {
                            final int removed = await state.removeDemoData();
                            if (!context.mounted) return;
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(removed == 0
                                    ? 'No demo messages to remove'
                                    : 'Removed $removed demo messages'),
                              ),
                            );
                          },
                          icon: const Icon(Icons.cleaning_services_outlined, size: 15),
                          label: Text('Remove demo data',
                              style: Typo.body(skin.textFaint, size: 11.5)),
                        ),
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: <Widget>[
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: state.busy
                                  ? null
                                  : () async {
                                      await state.syncInbox(full: true);
                                      if (!context.mounted) return;
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(
                                          content: Text(
                                              'Imported ${state.lastImported} new message(s)'),
                                        ),
                                      );
                                    },
                              icon: const Icon(Icons.download_rounded, size: 16),
                              label: const Text('Import'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                await state.loadDemoMessages();
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Demo inbox loaded')),
                                );
                              },
                              icon: const Icon(Icons.science_outlined, size: 16),
                              label: const Text('Demo data'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Glass(
                  padding: const EdgeInsets.all(4),
                  child: Column(
                    children: <Widget>[
                      ListTile(
                        onTap: () => _exportCsv,
                        leading: Icon(Icons.table_view_rounded,
                            size: 18, color: skin.textDim),
                        title: Text('Export transactions as CSV',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Every parsed movement with amount, category, account and '
                          'source sender — opens in Excel or Sheets. No SMS bodies.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                      ListTile(
                        onTap: () => _open(CleanupScreen(state: state)),
                        leading: Icon(Icons.cleaning_services_outlined,
                            size: 18, color: skin.textDim),
                        title: Text('Storage & cleanup',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Hide old OTPs, old promotions or blocked messages locally, with Undo.',
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                      ListTile(
                        onTap: () => _open(const AboutScreen()),
                        leading: Icon(Icons.info_outline_rounded,
                            size: 18, color: skin.textDim),
                        title: Text('About & privacy',
                            style: Typo.body(skin.text, size: 13.5,
                                weight: FontWeight.w500)),
                        subtitle: Text(
                          'Version, privacy promise, licences and source code.',
                            style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                        trailing: Icon(Icons.chevron_right_rounded,
                            size: 18, color: skin.textFaint),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                SectionHeader(
                  title: 'Sorting rules',
                  caption: '${widget.state.engine.senderRuleCount} sender, '
                      '${widget.state.engine.bodyRuleCount} body, '
                      '${widget.state.engine.negationCount} negation patterns ship with the app.',
                  trailing: TextButton(
                    onPressed: () => setState(() => _showRules = !_showRules),
                    child: Text(_showRules ? 'Hide' : 'Open'),
                  ),
                ),
                if (_showRules) ...<Widget>[
                  Glass(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          'Your rules run before the shipped table and win outright. Adding one re-sorts everything you have not corrected by hand.',
                          style: Typo.body(skin.textDim, size: 12.5, height: 1.45),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                initialValue: _kind,
                                decoration: const InputDecoration(labelText: 'Match on'),
                                dropdownColor: skin.surfaceAlt,
                                items: const <DropdownMenuItem<String>>[
                                  DropdownMenuItem(value: 'sender', child: Text('Sender')),
                                  DropdownMenuItem(value: 'body', child: Text('Message body')),
                                ],
                                onChanged: (String? v) => setState(() => _kind = v ?? 'sender'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: DropdownButtonFormField<String>(
                                initialValue: _category,
                                decoration: const InputDecoration(labelText: 'Move to'),
                                dropdownColor: skin.surfaceAlt,
                                items: <DropdownMenuItem<String>>[
                                  for (final String c in kCategoryOrder)
                                    DropdownMenuItem(value: c, child: Text(categoryLabel(c))),
                                ],
                                onChanged: (String? v) =>
                                    setState(() => _category = v ?? 'transaction'),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _pattern,
                          style: Typo.code(skin.text, size: 13, weight: FontWeight.w400),
                          decoration: const InputDecoration(
                            labelText: 'Pattern (regular expression)',
                            hintText: r'^VM-HDFCBAN',
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: <Widget>[
                            SizedBox(
                              width: 92,
                              child: TextField(
                                controller: _weight,
                                keyboardType: TextInputType.number,
                                decoration: const InputDecoration(labelText: 'Weight'),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: FilledButton(
                                onPressed: _addRule,
                                child: const Text('Add rule'),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (_rules.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 10),
                    Glass(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Column(
                        children: <Widget>[
                          for (int i = 0; i < _rules.length; i++)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              child: Row(
                                children: <Widget>[
                                  Icon(
                                    _rules[i]['kind'] == 'sender'
                                        ? Icons.alternate_email_rounded
                                        : Icons.text_fields_rounded,
                                    size: 15,
                                    color: skin.textFaint,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      '${_rules[i]['pattern']}',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: Typo.code(skin.text, size: 11.5, weight: FontWeight.w400),
                                    ),
                                  ),
                                  Text(
                                    categoryLabel('${_rules[i]['category']}'),
                                    style: Typo.body(
                                      skin.categoryColor('${_rules[i]['category']}'),
                                      size: 10.5,
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    // A bare × at the end of a rule row says nothing
                                    // to a screen reader, and this one deletes a rule.
                                    tooltip: 'Delete this rule',
                                    icon: Icon(Icons.close_rounded, size: 15, color: skin.textFaint),
                                    onPressed: () async {
                                      await widget.state.store
                                          .deleteUserRule((_rules[i]['id']! as num).toInt());
                                      await _loadRules();
                                      await widget.state.reclassifyAll();
                                    },
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Glass(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text('Try it', style: Typo.body(skin.text, size: 13, weight: FontWeight.w600)),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _testSender,
                          style: Typo.code(skin.text, size: 12.5, weight: FontWeight.w400),
                          decoration: const InputDecoration(labelText: 'Sender'),
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: _testBody,
                          maxLines: 3,
                          style: Typo.body(skin.text, size: 12.5),
                          decoration: const InputDecoration(labelText: 'Message'),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: OutlinedButton(onPressed: _runTest, child: const Text('Classify')),
                        ),
                        if (_testResult != null) ...<Widget>[
                          const SizedBox(height: 12),
                          Row(
                            children: <Widget>[
                              CategoryChip(_testResult!.category),
                              const SizedBox(width: 8),
                              Text(
                                '${(_testResult!.confidence * 100).round()}% confident',
                                style: Typo.body(skin.textDim, size: 11.5),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Text(
                            _testResult!.reason,
                            style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 18),
                const SectionHeader(title: 'Danger zone'),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text('Erase local data',
                                style: Typo.body(skin.text, size: 13.5, weight: FontWeight.w600)),
                            const SizedBox(height: 2),
                            Text(
                              'Removes every sorted message and parsed entity. Your SMS app keeps its copies.',
                              style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: skin.danger,
                          side: BorderSide(color: skin.danger.withValues(alpha: 0.5)),
                        ),
                        onPressed: () async {
                          final bool? ok = await showDialog<bool>(
                            context: context,
                            builder: (BuildContext ctx) => AlertDialog(
                              title: const Text('Erase everything?'),
                              content: const Text(
                                'This deletes the local copy and the rules you taught. Your messages stay in the phone\'s own SMS app.',
                              ),
                              actions: <Widget>[
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: const Text('Erase'),
                                ),
                              ],
                            ),
                          );
                          if (ok != true) return;
                          await widget.state.store.clearAll(includeRules: true);
                          await _loadRules();
                          // Snapshots and kept-alive tabs still describe the data
                          // that was just erased; drop and refresh them together.
                          await widget.state.onDataReplaced();
                        },
                        child: const Text('Erase'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 18),
                Glass(
                  padding: const EdgeInsets.all(14),
                  child: Row(
                    children: <Widget>[
                      Icon(Icons.grid_view_rounded, size: 18, color: skin.accent),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          buildVersionFooter(_appVersion),
                          style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Center(
                  child: Text(
                    kMadeByLine,
                    style: Typo.body(skin.textFaint, size: 11.5, height: 1.4),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Requirement-by-requirement report from the device's own PackageManager.
///
/// When Android refuses to offer the SMS role, this is the only way to find out
/// which of the four required components it is unhappy with. The labels and the
/// hints come from `core/role_outcome.dart`, where they are tested.
class _RoleChecklist extends StatelessWidget {
  const _RoleChecklist({required this.state, required this.skin});

  final AppState state;
  final Skin skin;

  @override
  Widget build(BuildContext context) {
    final Map<String, Object?> r = state.roleReport;
    final List<RoleCheck> checks = roleChecks(r);
    final String resolver = '${r['roleRequestResolver'] ?? ''}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('Device checks', style: Typo.label(skin.textFaint)),
        const SizedBox(height: 6),
        for (final RoleCheck check in checks)
          Padding(
            padding: const EdgeInsets.only(bottom: 3),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(check.ok ? Icons.check_rounded : Icons.close_rounded,
                      size: 13, color: check.ok ? skin.positive : skin.danger),
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(check.label,
                          style: Typo.body(skin.textDim, size: 11, height: 1.35)),
                      // A failed row that says what to do is the difference
                      // between a diagnosis and a red cross.
                      if (!check.ok && check.hint != null)
                        Text(check.hint!,
                            style: Typo.body(skin.danger, size: 10, height: 1.35)),
                    ],
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 2),
        Text(
          'Android ${r['sdk'] ?? '?'} · '
          '${resolver.isEmpty ? 'nothing answers the role prompt' : 'prompt: $resolver'}',
          style: Typo.body(skin.textFaint, size: 10, height: 1.35),
        ),
      ],
    );
  }
}

