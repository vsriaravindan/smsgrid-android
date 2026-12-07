/// SMSGrid — an open-source Android SMS organizer.
///
/// Replaces Microsoft SMS Organizer (retires 17 Jan 2027): sorts every message
/// into Personal / Transactions / Orders / Promotions / Spam, pulls out OTPs
/// with a countdown, builds a passbook from bank SMS, and turns bills, tickets
/// and parcels into reminders.
///
/// Everything happens on the device. Nothing is uploaded, there is no account,
/// and the only permission it asks for is the one it cannot work without:
/// reading your text messages.
library;

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'src/app_state.dart';
import 'src/core/rules.dart';
import 'src/ui/inbox_screen.dart';
import 'src/ui/settings_screens.dart';
import 'src/ui/theme.dart';
import 'src/ui/tools_screens.dart';

void main() {
  runApp(const SmsGridApp());
}

class SmsGridApp extends StatefulWidget {
  const SmsGridApp({super.key});

  @override
  State<SmsGridApp> createState() => _SmsGridAppState();
}

class _SmsGridAppState extends State<SmsGridApp> {
  final AppState _state = AppState();
  bool _dark = false;

  @override
  void initState() {
    super.initState();
    _state.boot().then((_) => _checkPermission());
  }

  Future<void> _checkPermission() async {
    final PermissionStatus status = await Permission.sms.status;
    if (status.isGranted) {
      await _state.syncInbox();
    } else if (!_state.phase.isBlocking) {
      await _state.requestPermissionAndSync();
    }
  }

  @override
  void dispose() {
    _state.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SMSGrid',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(_dark ? Brightness.dark : Brightness.light),
      home: AnimatedBuilder(
        animation: _state,
        builder: (BuildContext context, _) {
          if (_state.phase == AppPhase.loading) {
            return const _Splash();
          }
          if (_state.phase == AppPhase.needsPermission ||
              _state.phase == AppPhase.permissionDenied) {
            return _PermissionScreen(
              denied: _state.phase == AppPhase.permissionDenied,
              onGranted: () async {
                await _state.requestPermissionAndSync();
              },
              onDemo: () async {
                await _state.boot();
                await _state.loadDemoMessages();
              },
            );
          }
          if (_state.phase == AppPhase.error) {
            return _ErrorScreen(message: _state.error ?? 'Unknown error');
          }
          return HomeShell(
            state: _state,
            isDark: _dark,
            onThemeChanged: (bool value) => setState(() => _dark = value),
          );
        },
      ),
    );
  }
}

extension on AppPhase {
  bool get isBlocking =>
      this == AppPhase.permissionDenied || this == AppPhase.needsPermission;
}

class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(
                color: kAccent,
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Icon(Icons.grid_view_rounded, color: Colors.white, size: 30),
            ),
            const SizedBox(height: 16),
            const Text(
              'SMSGrid',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, letterSpacing: -0.4),
            ),
            const SizedBox(height: 20),
            const SizedBox(
              width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ),
      ),
    );
  }
}

/// First run: explain the permission before asking, and offer the demo inbox so
/// the app is usable without handing over SMS.
class _PermissionScreen extends StatelessWidget {
  const _PermissionScreen({
    required this.denied,
    required this.onGranted,
    required this.onDemo,
  });

  final bool denied;
  final Future<void> Function() onGranted;
  final Future<void> Function() onDemo;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Container(
                  width: 52,
                  height: 52,
                  decoration: BoxDecoration(
                    color: kAccent,
                    borderRadius: BorderRadius.circular(15),
                  ),
                  child: const Icon(Icons.grid_view_rounded, color: Colors.white, size: 28),
                ),
                const SizedBox(height: 22),
                Text(
                  denied ? 'SMS access was declined' : 'Your messages, sorted',
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.6,
                    height: 1.15,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  denied
                      ? 'SMSGrid cannot read your inbox without this permission. You can grant it in system settings, or look around with the demo inbox instead.'
                      : 'SMSGrid reads your SMS so it can sort it: transactions, orders, promotions and spam, with OTPs pulled out and bank messages turned into a passbook. That is the whole reason it needs the permission — and it is the only permission it asks for.',
                  style: TextStyle(
                    fontSize: 14.5,
                    height: 1.55,
                    color: Theme.of(context).brightness == Brightness.dark
                        ? Colors.white60
                        : const Color(0xFF5C6270),
                  ),
                ),
                const SizedBox(height: 18),
                for (final List<String> row in const <List<String>>[
                  <String>['Runs entirely on this phone', 'No account, no server, no telemetry'],
                  <String>['Reads SMS only', 'It never sends, deletes or edits a message'],
                  <String>['Free and open source', 'MIT licensed, from Microsoft\'s retired app'],
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        const Icon(Icons.check_circle_rounded, size: 17, color: Color(0xFF1E9E6A)),
                        const SizedBox(width: 9),
                        Expanded(
                          child: RichText(
                            text: TextSpan(
                              style: TextStyle(
                                fontSize: 13,
                                height: 1.45,
                                color: Theme.of(context).brightness == Brightness.dark
                                    ? Colors.white70
                                    : const Color(0xFF3C4149),
                              ),
                              children: <TextSpan>[
                                TextSpan(
                                  text: row[0],
                                  style: const TextStyle(fontWeight: FontWeight.w600),
                                ),
                                const TextSpan(text: '  '),
                                TextSpan(
                                  text: row[1],
                                  style: TextStyle(
                                    color: Theme.of(context).brightness == Brightness.dark
                                        ? Colors.white38
                                        : Colors.black45,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: denied ? () => openAppSettings() : onGranted,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Text(denied ? 'Open system settings' : 'Allow SMS access and sort'),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: onDemo,
                    child: const Text('Just show me the demo inbox'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ErrorScreen extends StatelessWidget {
  const _ErrorScreen({required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              const Icon(Icons.error_outline, size: 40, color: Color(0xFFE05252)),
              const SizedBox(height: 14),
              const Text('Something went wrong', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Text(message, textAlign: TextAlign.center, style: const TextStyle(fontSize: 13)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Bottom-nav shell holding the seven destinations.
class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.state,
    required this.isDark,
    required this.onThemeChanged,
  });

  final AppState state;
  final bool isDark;
  final ValueChanged<bool> onThemeChanged;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _index = 0;
  String _category = 'all';
  int _epoch = 0;

  static const List<({IconData icon, IconData active, String label})> _tabs =
      <({IconData icon, IconData active, String label})>[
    (icon: Icons.inbox_outlined, active: Icons.inbox, label: 'Inbox'),
    (icon: Icons.password_outlined, active: Icons.password, label: 'Codes'),
    (icon: Icons.account_balance_wallet_outlined, active: Icons.account_balance_wallet, label: 'Money'),
    (icon: Icons.notifications_none, active: Icons.notifications, label: 'Reminders'),
    (icon: Icons.local_shipping_outlined, active: Icons.local_shipping, label: 'Tracking'),
    (icon: Icons.tune, active: Icons.tune, label: 'Rules'),
    (icon: Icons.settings_outlined, active: Icons.settings, label: 'Settings'),
  ];

  Future<void> _refresh() async {
    await widget.state.syncInbox();
    setState(() => _epoch++);
  }

  @override
  Widget build(BuildContext context) {
    final Widget body;
    switch (_index) {
      case 1:
        body = CodesScreen(key: ValueKey<int>(_epoch), state: widget.state);
        break;
      case 2:
        body = MoneyScreen(key: ValueKey<int>(_epoch), state: widget.state);
        break;
      case 3:
        body = RemindersScreen(key: ValueKey<int>(_epoch), state: widget.state);
        break;
      case 4:
        body = TrackingScreen(key: ValueKey<int>(_epoch), state: widget.state);
        break;
      case 5:
        body = RulesScreen(state: widget.state);
        break;
      case 6:
        body = SettingsScreen(
          state: widget.state,
          isDark: widget.isDark,
          onThemeChanged: (bool v) {
            widget.onThemeChanged(v);
            setState(() => _epoch++);
          },
        );
        break;
      default:
        body = Column(
          children: <Widget>[
            if (_category != 'all')
              SizedBox(
                height: 0,
                child: Text('', style: TextStyle(fontSize: 0)),
              ),
            Expanded(
              child: InboxScreen(
                key: ValueKey<String>('$_category-$_epoch'),
                state: widget.state,
                category: _category,
                onRefresh: _refresh,
              ),
            ),
            _CategoryStrip(
              selected: _category,
              onSelect: (String c) => setState(() => _category = c),
            ),
          ],
        );
    }

    return Scaffold(
      body: body,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (int i) => setState(() => _index = i),
        destinations: <Widget>[
          for (final ({IconData icon, IconData active, String label}) tab in _tabs)
            NavigationDestination(
              icon: Icon(tab.icon),
              selectedIcon: Icon(tab.active),
              label: tab.label,
            ),
        ],
      ),
    );
  }
}

/// Horizontal category switcher above the bottom nav.
class _CategoryStrip extends StatelessWidget {
  const _CategoryStrip({required this.selected, required this.onSelect});

  final String selected;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF161A20) : Colors.white,
        border: Border(
          top: BorderSide(color: dark ? const Color(0xFF232830) : const Color(0xFFEDEFF3)),
        ),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 44,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            children: <Widget>[
              for (final String c in <String>['all', ...kCategories, 'starred'])
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: ChoiceChip(
                    label: Text(
                      c == 'all' ? 'All' : c == 'starred' ? 'Starred' : categoryLabel(c),
                      style: const TextStyle(fontSize: 12),
                    ),
                    selected: selected == c,
                    onSelected: (_) => onSelect(c),
                    visualDensity: VisualDensity.compact,
                    showCheckmark: false,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
