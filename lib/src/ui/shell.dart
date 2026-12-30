/// The adaptive shell: a rail on wide screens, a bar on phones.
///
/// Five destinations, not seven. Tracking folded into Reminders (a parcel is a
/// reminder with a stepper) and Rules folded into Settings (a rule is
/// configuration), which removed the duplicated category strip the previous
/// build carried under the inbox and the cramped seven-item bar underneath it.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor. Migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'dart:async';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data/store.dart';
import 'compose_screen.dart';
import 'design.dart';
import 'inbox_screen.dart';
import 'money_screen.dart';
import 'reminders_screen.dart';
import 'sender_thread_screen.dart';
import 'settings_screen.dart';

class AppShell extends StatefulWidget {
  const AppShell({super.key, required this.state, this.initialIndex = 0});

  final AppState state;

  /// Which tab opens first. Always the inbox in the app; the screenshot harness
  /// needs to reach Settings at desktop width, and tapping through four
  /// destinations to capture one of them would show the last tap, not the screen.
  final int initialIndex;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  late int _index = widget.initialIndex;

  /// Tabs whose screen has been opened at least once. Once built, a screen stays
  /// alive in the [IndexedStack] so switching back is instant instead of
  /// re-querying the database behind a spinner every single visit. Tabs are
  /// still created lazily: a tab that was never opened costs nothing at launch.
  late final Set<int> _built = <int>{widget.initialIndex};

  void _select(int index) {
    if (index == _index) return;
    setState(() {
      _index = index;
      _built.add(index);
    });
  }

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_onStateChanged);
    // A notification tap that launched the app was captured before this shell
    // existed; open it now that there is a navigator to push onto.
    _maybeOpenPendingNotification();
    _maybeOpenPendingShortcut();
  }

  @override
  void dispose() {
    widget.state.removeListener(_onStateChanged);
    super.dispose();
  }

  /// A `sms:` intent or a tapped notification can arrive while the app is
  /// already open, so both are checked on every state change as well as startup.
  void _onStateChanged() {
    if (!mounted) return;
    final ({String to, String body})? pending = widget.state.pendingCompose;
    if (pending != null) {
      widget.state.clearComposeIntent();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ComposeScreen(
              state: widget.state,
              initialTo: pending.to,
              initialBody: pending.body,
            ),
          ),
        );
      });
    }
    _maybeOpenPendingNotification();
    _maybeOpenPendingShortcut();
  }

  /// A launcher long-press shortcut: New message, Reminders, or the latest
  /// conversation.
  void _maybeOpenPendingShortcut() {
    final String? shortcut = widget.state.pendingShortcut;
    if (shortcut == null || !mounted || !widget.state.isReady) return;
    widget.state.clearShortcutIntent();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      switch (shortcut) {
        case 'new_message':
          await _openCompose();
        case 'reminders':
          _select(2);
        case 'latest':
          try {
            final List<Map<String, Object?>> rows =
                await widget.state.store.messages(limit: 1);
            if (!mounted || rows.isEmpty) return;
            final String address = '${rows.first['sender'] ?? ''}'.trim();
            if (address.isEmpty) return;
            await Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => SenderThreadScreen(
                  state: widget.state,
                  address: address,
                ),
              ),
            );
          } catch (_) {}
      }
    });
  }

  /// Open the SMS a tapped notification announced — never just the inbox.
  void _maybeOpenPendingNotification() {
    final ({String sender, int date})? open = widget.state.pendingOpen;
    if (open == null || !mounted || !widget.state.isReady) return;
    widget.state.clearOpenIntent();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _openNotificationMessage(open.sender, open.date);
    });
  }

  Future<void> _openNotificationMessage(String sender, int date) async {
    final Store store = widget.state.store;
    // Tapping the card consumed it; drop its bundled history too so the next
    // message from this sender starts a fresh card.
    unawaited(widget.state.dismissConversationNotification(sender));
    Map<String, Object?>? found;
    try {
      final List<Map<String, Object?>> rows =
          await store.messagesFromSender(sender, limit: 100);
      Map<String, Object?>? nearest;
      int best = 1 << 62;
      for (final Map<String, Object?> row in rows) {
        final int at = ((row['received_at'] as num?) ?? 0).toInt();
        final int diff = (at - date).abs();
        if (diff < best) {
          best = diff;
          nearest = row;
        }
        if (date > 0 && diff <= 2000) {
          found = row;
          break;
        }
      }
      // Timestamps match exactly for notifications posted from the receiver,
      // but an OTP alert stamps "now": accept the nearest message within 5 min.
      if (found == null && date > 0 && best <= 5 * 60 * 1000) found = nearest;
    } catch (_) {
      found = null;
    }
    if (!mounted) return;
    if (found != null) {
      final int id = ((found['id'] as num?) ?? 0).toInt();
      if (id > 0) {
        try {
          await store.markRead(id);
          await widget.state.refreshCounts();
        } catch (_) {}
        final Map<String, Object?>? live =
            id > 0 ? await store.liveMessage(id) : null;
        if (!mounted) return;
        if (live != null) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => MessageDetailScreen(
                state: widget.state,
                message: live,
              ),
            ),
          );
          return;
        }
      }
    }
    // The message was not imported yet or was hidden: open that sender's
    // conversation instead of leaving the owner at a bare inbox.
    if (sender.trim().isEmpty || !mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SenderThreadScreen(
          state: widget.state,
          address: sender,
        ),
      ),
    );
  }

  Future<void> _openCompose() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ComposeScreen(state: widget.state),
      ),
    );
    if (!mounted) return;
    await widget.state.refreshCounts();
  }

  static const List<_Dest> _destinations = <_Dest>[
    _Dest('Inbox', Icons.inbox_outlined, Icons.inbox_rounded),
    _Dest(
      'Money',
      Icons.account_balance_wallet_outlined,
      Icons.account_balance_wallet_rounded,
    ),
    _Dest('Tracker', Icons.track_changes_outlined, Icons.track_changes_rounded),
    // A mechanical gear rather than the stock sliders: settings reads as
    // engineering, which is what this app is.
    _Dest('Settings', Icons.settings_outlined, Icons.settings_rounded),
  ];

  Widget _screen(int index) {
    switch (index) {
      case 1:
        return MoneyScreen(state: widget.state);
      case 2:
        return RemindersScreen(state: widget.state);
      case 3:
        return SettingsScreen(state: widget.state);
      default:
        return InboxScreen(state: widget.state);
    }
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    // Kept-alive tabs: switching back shows the screen exactly as it was and
    // screens refresh themselves in place when new messages land (dataVersion).
    final Widget body = IndexedStack(
      index: _index,
      sizing: StackFit.expand,
      children: <Widget>[
        for (int i = 0; i < _destinations.length; i++)
          if (_built.contains(i))
            KeyedSubtree(key: ValueKey<int>(i), child: _screen(i))
          else
            const SizedBox.shrink(),
      ],
    );

    return Aurora(
      // The rail and the bottom bar contain ink controls and are not inside a
      // PageFrame, so the shell itself has to provide the Material ancestor.
      child: Material(
        type: MaterialType.transparency,
        child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final bool wide = constraints.maxWidth >= 940;
          if (wide) {
            return Row(
              children: <Widget>[
                _Rail(
                  destinations: _destinations,
                  index: _index,
                  onSelect: _select,
                ),
                Expanded(child: body),
              ],
            );
          }
          return Column(
            children: <Widget>[
              Expanded(child: body),
              _Bar(
                destinations: _destinations,
                index: _index,
                unread: widget.state.unreadCount,
                onSelect: _select,
                onCompose: _openCompose,
                skin: skin,
              ),
            ],
          );
          },
        ),
      ),
    );
  }
}

class _Dest {
  const _Dest(this.label, this.icon, this.activeIcon);
  final String label;
  final IconData icon;
  final IconData activeIcon;
}

/// Safe area + a readable measure. On a 1440px window the content does not
/// stretch to 1300 characters wide; it sits in a 1060px column.
class PageFrame extends StatelessWidget {
  const PageFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    // The screens paint their own backgrounds, so there is no Scaffold here — but
    // InkWell and every Material control need a Material ancestor to draw onto.
    // A transparent one at this level keeps ink splashes working without adding a
    // surface that would paint over the aurora.
    return Material(
      type: MaterialType.transparency,
      child: SafeArea(
        bottom: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1060),
            child: child,
          ),
        ),
      ),
    );
  }
}

/// The screen header: a big title, an optional caption, and actions.
class ScreenHeader extends StatelessWidget {
  const ScreenHeader({
    super.key,
    required this.title,
    this.caption,
    this.actions = const <Widget>[],
    this.trailing,
  });

  final String title;
  final String? caption;
  final List<Widget> actions;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ShaderMask(
                  blendMode: BlendMode.srcIn,
                  shaderCallback: (Rect bounds) => LinearGradient(
                    colors: <Color>[skin.text, skin.text.withValues(alpha: 0.82)],
                  ).createShader(bounds),
                  child: Text(
                    title,
                    // Ellipsis rather than a mid-word break: with several actions
                    // beside it, "Inbox" was rendering as "Inbo" / "x".
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Typo.hero(skin.text),
                  ),
                ),
                if (caption != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      caption!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Typo.body(skin.textDim, size: 12.5),
                    ),
                  ),
              ],
            ),
          ),
          ...actions,
          ?trailing,
        ],
      ),
    );
  }
}

/// A round, glassy icon button.
class RoundButton extends StatelessWidget {
  const RoundButton({
    super.key,
    required this.icon,
    required this.onPressed,
    this.tooltip,
    this.color,
    this.badge,
  });

  final IconData icon;
  final VoidCallback? onPressed;
  final String? tooltip;
  final Color? color;
  final int? badge;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final Color tint = color ?? skin.textDim;
    final Widget button = Material(
      color: Colors.transparent,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onPressed,
        // 48x48 of tappable area around a 40px disc: the visual stays restrained
        // but the target meets the accessibility minimum.
        child: Padding(
          padding: const EdgeInsets.only(left: 6),
          child: SizedBox(
            width: 48,
            height: 48,
            child: Center(
              child: Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: skin.surface.withValues(alpha: 0.7),
                  border: Border.all(color: skin.line),
                ),
                child: Icon(icon, size: 18, color: tint),
              ),
            ),
          ),
        ),
      ),
    );
    final Widget withBadge = badge == null || badge == 0
        ? button
        : Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              button,
              Positioned(
                right: 0,
                top: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  decoration: BoxDecoration(
                    color: skin.accent2,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: skin.bg, width: 1.5),
                  ),
                  child: Text(
                    '$badge',
                    style: Typo.num(skin.bg, size: 9, weight: FontWeight.w700),
                  ),
                ),
              ),
            ],
          );
    if (tooltip == null) return withBadge;
    return Tooltip(message: tooltip!, child: withBadge);
  }
}

class _Bar extends StatelessWidget {
  const _Bar({
    required this.destinations,
    required this.index,
    required this.onSelect,
    required this.onCompose,
    required this.skin,
    required this.unread,
  });

  final List<_Dest> destinations;
  final int index;
  final ValueChanged<int> onSelect;
  final VoidCallback onCompose;
  final Skin skin;
  final int unread;

  @override
  Widget build(BuildContext context) {
    final List<Widget> items = <Widget>[];
    for (int i = 0; i < destinations.length; i++) {
      if (i == 2) {
        items.add(Expanded(
          child: _BarComposeButton(skin: skin, onTap: onCompose),
        ));
      }
      items.add(Expanded(
        child: _BarItem(
          dest: destinations[i],
          selected: i == index,
          skin: skin,
          badge: i == 0 ? unread : 0,
          onTap: () => onSelect(i),
        ),
      ));
    }
    return Container(
      decoration: BoxDecoration(
        color: Color.alphaBlend(skin.surface.withValues(alpha: 0.94), skin.bg),
        border: Border(top: BorderSide(color: skin.line)),
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(height: 62, child: Row(children: items)),
      ),
    );
  }
}

/// The compose affordance in the phone's bottom bar: a plus between Money and
/// Due, opening the new-message screen.
///
/// The first pass was a rainbow-gradient orb with a pink halo floating in a
/// flat bar — it read as a sticker from another app. It now uses the theme's
/// own accent (the same teal as the selected tab), a soft single shadow, and
/// the same icon-plus-label rhythm as the four tabs beside it, so the bar
/// looks like one control group on both dark and light skins.
class _BarComposeButton extends StatelessWidget {
  const _BarComposeButton({required this.skin, required this.onTap});

  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      key: const Key('bottom-compose'),
      message: 'New message',
      child: Semantics(
        button: true,
        label: 'New message',
        onTap: onTap,
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: onTap,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: skin.accent,
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: <BoxShadow>[
                    BoxShadow(
                      color: skin.accent.withValues(alpha: 0.28),
                      blurRadius: 12,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: Icon(Icons.add_rounded, size: 22, color: skin.bg),
              ),
              const SizedBox(height: 2),
              Text(
                'New',
                style: Typo.body(
                  skin.accent,
                  size: 10,
                  height: 1.1,
                  weight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BarItem extends StatelessWidget {
  const _BarItem({
    required this.dest,
    required this.selected,
    required this.skin,
    required this.onTap,
    required this.badge,
  });

  final _Dest dest;
  final bool selected;
  final Skin skin;
  final VoidCallback onTap;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final Color tint = selected ? skin.accent : skin.textFaint;
    return InkWell(
      onTap: onTap,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(999),
                  color: selected ? skin.accent.withValues(alpha: 0.12) : Colors.transparent,
                ),
                child: Icon(selected ? dest.activeIcon : dest.icon, size: 20, color: tint),
              ),
              if (badge > 0)
                Positioned(
                  right: -2,
                  top: -5,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    constraints: const BoxConstraints(minWidth: 15),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: skin.accent2,
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(color: skin.bg, width: 1.2),
                    ),
                    child: Text(
                      badge > 99 ? '99+' : '$badge',
                      style: Typo.num(
                        Colors.white,
                        size: 8.5,
                        weight: FontWeight.w700,
                        tracking: 0,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            dest.label,
            style: Typo.body(tint, size: 10, height: 1.1, weight: selected ? FontWeight.w600 : FontWeight.w500),
          ),
        ],
      ),
    );
  }
}

class _Rail extends StatelessWidget {
  const _Rail({required this.destinations, required this.index, required this.onSelect});

  final List<_Dest> destinations;
  final int index;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    return Container(
      width: 92,
      decoration: BoxDecoration(
        color: Color.alphaBlend(skin.surface.withValues(alpha: 0.55), skin.bg),
        border: Border(right: BorderSide(color: skin.line)),
      ),
      child: SafeArea(
        child: Column(
          children: <Widget>[
            const SizedBox(height: 18),
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(11),
                gradient: skin.accentSweep,
              ),
              child: const Icon(Icons.grid_view_rounded, size: 18, color: Color(0xFF05070C)),
            ),
            const SizedBox(height: 22),
            for (int i = 0; i < destinations.length; i++)
              _RailItem(
                dest: destinations[i],
                selected: i == index,
                skin: skin,
                onTap: () => onSelect(i),
              ),
            const Spacer(),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.dest,
    required this.selected,
    required this.skin,
    required this.onTap,
  });

  final _Dest dest;
  final bool selected;
  final Skin skin;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color tint = selected ? skin.accent : skin.textFaint;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          height: 56,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: selected ? skin.accent.withValues(alpha: 0.10) : Colors.transparent,
            border: Border.all(
              color: selected ? skin.accent.withValues(alpha: 0.35) : Colors.transparent,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(selected ? dest.activeIcon : dest.icon, size: 19, color: tint),
              const SizedBox(height: 4),
              Text(
                dest.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Typo.body(tint, size: 9.5, height: 1.1),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
