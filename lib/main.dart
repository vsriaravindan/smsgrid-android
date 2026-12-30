/// SMSGrid — an open-source Android SMS organizer.
///
/// Replaces Microsoft SMS Organizer (retires 17 Jan 2027): sorts every message
/// into Personal / Transactions / Orders / Promotions / Spam, pulls out OTPs
/// with a live countdown, builds a passbook from bank SMS, and turns bills,
/// tickets and parcels into reminders that actually notify.
///
/// Everything happens on the device. Nothing is uploaded, there is no account,
/// and the only permissions it asks for are the ones it cannot work without.
library;

import 'dart:async';

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException;
import 'package:permission_handler/permission_handler.dart';

import 'src/app_state.dart';
// Imported for its @pragma('vm:entry-point') backgroundMain: without the import
// the headless SMS entry point is not compiled into the release snapshot, so the
// receiver's engine could not find it and background SMS produced no alert.
import 'src/background.dart' as background;
import 'src/ui/design.dart';
import 'src/ui/role_warning.dart';
import 'src/ui/shell.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Never taken at runtime; it exists so the AOT compiler sees the background
  // entry point as referenced from main as well as through its vm pragma.
  if (const bool.fromEnvironment('smsgrid.unreachable')) {
    background.backgroundMain();
  }
  runApp(const SmsGridApp());
}

class SmsGridApp extends StatefulWidget {
  const SmsGridApp({super.key});

  @override
  State<SmsGridApp> createState() => _SmsGridAppState();
}

class _SmsGridAppState extends State<SmsGridApp> with WidgetsBindingObserver {
  final AppState _state = AppState();
  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _state.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    switch (lifecycle) {
      case AppLifecycleState.resumed:
        _state.startWatching();
        unawaited(_state.resume());
      case AppLifecycleState.paused:
        _state.stopWatching();
        // Leaving the app re-arms the fingerprint lock, so the next glance
        // shows hidden balances until the owner unlocks again.
        _state.lockBalanceAgain();
      case AppLifecycleState.inactive:
        _state.stopWatching();
      default:
        break;
    }
  }

  /// Boot, then decide what the first screen is.
  ///
  /// Permission is asked for *after* the explainer, never on launch: an app that
  /// demands SMS access before saying why gets denied, and on Android a
  /// permanent denial cannot be undone from inside the app.
  ///
  /// The SMS *role*, unlike the permission, is asked for on launch and without an
  /// explainer of our own — because Android has one. Its dialog is the whole
  /// explanation, it is what every SMS app shows, and the owner asked for exactly
  /// this: "like other apps I want to show it automatically rather than manual
  /// change". Before this the request had one caller, a button in Settings, so a
  /// fresh install sat as a non-default SMS app indefinitely while Android routed
  /// every new message to whatever app held the role.
  ///
  /// Offered once per launch at most ([AppState.offerDefaultSmsRole] enforces it),
  /// only when the app is on screen, and never blocking: a decline leaves the app
  /// working read-only with the Settings button as the manual fallback.
  Future<void> _start() async {
    await _state.boot();
    if (!mounted) return;
    try {
      final PermissionStatus status = await Permission.sms.status;
      if (status.isGranted) {
        // Paint the stored inbox first: the sweep runs underneath and the list
        // reloads itself when new messages land (dataVersion). Awaiting the
        // sweep here kept every launch on the loading screen for the length of
        // the ContentResolver read.
        _state.startWatching();
        unawaited(_state.checkNotificationOpen());
        // Incremental only. A due full sweep is deferred by AppState so the
        // inbox and the other tabs never queue behind a whole-mailbox import.
        unawaited(_state.syncInbox(allowFull: false));
      } else if (!status.isPermanentlyDenied) {
        _state.showPermissionGate();
      }
      // After the first frame, so the system dialog is not competing with the
      // app's own first paint, and so a phone that already holds the role costs
      // one cheap check and no dialog.
      if (mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (!mounted) return;
          // The system role chooser says nothing about MMS, so show the
          // consequence first. Declining leaves SMSGrid read-only with the
          // Settings button as the manual path.
          final BuildContext? navCtx = _navigatorKey.currentContext;
          if (!_state.isDefaultSmsApp && navCtx != null && navCtx.mounted) {
            final bool proceed = await confirmDefaultSmsWithMmsWarning(
              navCtx,
              continueLabel: 'Continue',
            );
            if (!proceed) return;
          }
          if (!mounted) return;
          unawaited(_state.offerDefaultSmsRole());
        });
      }
    } on MissingPluginException {
      // No platform channels (tests, desktop). The permission screen offers the
      // demo inbox, so the app is still explorable.
      _state.showPermissionGate();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _state,
      builder: (BuildContext context, Widget? _) {
        final Skin skin = _resolveSkin(context);
        return MaterialApp(
          navigatorKey: _navigatorKey,
          title: 'SMSGrid',
          debugShowCheckedModeBanner: false,
          theme: themeFor(skin),
          home: SkinScope(
            skin: skin,
            child: Builder(
              builder: (BuildContext context) {
                // Text scaling is respected up to a point: past 1.45 the dense
                // list rows stop being legible rather than merely larger. The
                // owner's in-app size choice multiplies the system scale.
                final MediaQueryData mq = MediaQuery.of(context);
                final double scale =
                    (mq.textScaler.scale(1) * _state.fontScale).clamp(0.8, 1.55);
                return MediaQuery(
                  data: mq.copyWith(textScaler: TextScaler.linear(scale)),
                  child: _home(context),
                );
              },
            ),
          ),
        );
      },
    );
  }

  Widget _home(BuildContext context) {
    switch (_state.phase) {
      case AppPhase.loading:
        return const _Splash();
      case AppPhase.needsPermission:
      case AppPhase.permissionDenied:
      case AppPhase.permissionPermanentlyDenied:
        return _PermissionScreen(state: _state);
      case AppPhase.error:
        return _ErrorScreen(message: _state.error ?? 'Unknown error', state: _state);
      case AppPhase.ready:
        return AppShell(state: _state);
    }
  }

  Skin _resolveSkin(BuildContext context) {
    switch (_state.themeMode) {
      case AppThemeMode.light:
        return Skin.lightSkin;
      case AppThemeMode.dark:
        return Skin.darkSkin;
      case AppThemeMode.system:
        final Brightness platform =
            WidgetsBinding.instance.platformDispatcher.platformBrightness;
        return platform == Brightness.dark ? Skin.darkSkin : Skin.lightSkin;
    }
  }
}

class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Image.asset(
                'assets/logo_mark.png',
                width: 96,
                height: 96,
                filterQuality: FilterQuality.medium,
              ),
              const SizedBox(height: 20),
              Text('SMSGrid', style: Typo.hero(skin.text, size: 24)),
              const SizedBox(height: 20),
              SizedBox(
                width: 90,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: LinearProgressIndicator(
                    minHeight: 2,
                    backgroundColor: skin.line,
                    valueColor: AlwaysStoppedAnimation<Color>(skin.accent),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// First run: explain before asking, and offer the demo inbox so the app is
/// usable without handing over SMS at all.
class _PermissionScreen extends StatelessWidget {
  const _PermissionScreen({required this.state});

  final AppState state;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final bool denied = state.phase == AppPhase.permissionDenied;
    final bool blocked = state.phase == AppPhase.permissionPermanentlyDenied;

    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(26),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 520),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Container(
                      width: 54,
                      height: 54,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        gradient: skin.accentSweep,
                        boxShadow: <BoxShadow>[
                          BoxShadow(color: skin.accent.withValues(alpha: 0.3), blurRadius: 28),
                        ],
                      ),
                      child: const Icon(Icons.grid_view_rounded,
                          color: Color(0xFF04060A), size: 26),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      blocked
                          ? 'SMS access is blocked'
                          : denied
                              ? 'SMS access was declined'
                              : 'Your messages,\nsorted.',
                      style: Typo.hero(skin.text, size: 32),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      blocked
                          ? 'Android will not ask again. Enable "Messages" in system settings, then come back — or explore the demo inbox now.'
                          : 'SMSGrid reads your texts so it can rank them: what needs you today at the top, the rest behind it. Codes are lifted out with a countdown, bank messages become a passbook, and bills become reminders that notify you a day early.',
                      style: Typo.body(skin.textDim, size: 14, height: 1.6),
                    ),
                    // One line about the SMS role, and only when there is
                    // something true to say. Android's own dialog has just been
                    // shown; this is what to do if it was answered "no" or was
                    // swallowed by an OEM skin. Never a wall of text, and never a
                    // claim that the dialog appeared — this machine has no device.
                    if (state.launchRoleNote.isNotEmpty) ...<Widget>[
                      const SizedBox(height: 14),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.only(top: 1.5),
                            child: Icon(Icons.info_outline_rounded,
                                size: 13, color: skin.textFaint),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(state.launchRoleNote,
                                style: Typo.body(skin.textFaint, size: 11.5, height: 1.45)),
                          ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 22),
                    for (final (String, String) item in <(String, String)>[
                      ('Runs entirely on this phone', 'No account, no server, no telemetry'),
                      ('Sends only what you write', 'No drafts, no automatic replies'),
                      ('Backups are off', 'Your message database is excluded from cloud backup'),
                    ])
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Container(
                              margin: const EdgeInsets.only(top: 3),
                              width: 16,
                              height: 16,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: skin.positive.withValues(alpha: 0.15),
                              ),
                              child: Icon(Icons.check_rounded, size: 11, color: skin.positive),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text.rich(
                                TextSpan(
                                  children: <InlineSpan>[
                                    TextSpan(
                                      text: '${item.$1}  ',
                                      style: Typo.body(skin.text, size: 12.5,
                                          weight: FontWeight.w600),
                                    ),
                                    TextSpan(
                                      text: item.$2,
                                      style: Typo.body(skin.textFaint, size: 12.5),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: () async {
                          if (blocked) {
                            await openAppSettings();
                            return;
                          }
                          await state.requestPermissionAndSync();
                          state.startWatching();
                        },
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 15),
                        ),
                        child: Text(blocked ? 'Open system settings' : 'Allow SMS access'),
                      ),
                    ),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: TextButton(
                        onPressed: () async {
                          await state.loadDemoMessages();
                        },
                        child: const Text('Explore with the demo inbox'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  const _ErrorScreen({required this.message, required this.state});

  final String message;
  final AppState state;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(Icons.error_outline_rounded, size: 40, color: skin.danger),
                const SizedBox(height: 14),
                Text('Something went wrong', style: Typo.title(skin.text, size: 18)),
                const SizedBox(height: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: Text(
                    message,
                    textAlign: TextAlign.center,
                    style: Typo.body(skin.textDim, size: 12.5, height: 1.5),
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: () async {
                    await state.boot();
                  },
                  child: const Text('Try again'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
