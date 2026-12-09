/// Choosing a recipient from this phone's contacts.
///
/// This is the only place in the app that asks for READ_CONTACTS out loud. The
/// inbox resolves names for numbers it already has, silently, and either works or
/// shows the number — asking there would be a prompt with no visible cause. Here
/// the owner has tapped a person icon, so a permission sheet is the expected
/// answer to their own request.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package newer than this app's dependency floor; migrating is a separate change.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:permission_handler/permission_handler.dart';

import '../data/sms_bridge.dart';
import 'design.dart';
import 'shell.dart';

/// A modal sheet that searches the phone's contacts and returns the chosen one.
class ContactPickerSheet extends StatefulWidget {
  const ContactPickerSheet({super.key, required this.bridge, required this.skin});

  /// The one platform call this sheet makes, passed in rather than reached
  /// through [AppState]: a picker needs search, not the whole application.
  final SmsBridge bridge;

  /// The palette to paint with.
  ///
  /// Read from the caller instead of `SkinScope.of(context)` because a modal
  /// route is a sibling of the page in the navigator overlay, not a descendant
  /// of the page's [SkinScope] — reading it here would silently fall back to the
  /// dark palette on a light theme.
  final Skin skin;

  /// Open the sheet and return the person the owner tapped, or null if dismissed.
  static Future<({String name, String number})?> show(
    BuildContext context, {
    required SmsBridge bridge,
    required Skin skin,
  }) {
    return showModalBottomSheet<({String name, String number})>(
      context: context,
      // Scroll controlled so the sheet can grow past the default half-screen
      // height when the keyboard is up; without it the list is clipped to a
      // strip of two names on a short phone.
      isScrollControlled: true,
      useSafeArea: true,
      // The sheet paints its own glass surface. Material's default would draw an
      // opaque rectangle over the aurora and break the one visual language.
      backgroundColor: Colors.transparent,
      barrierColor: Colors.black.withValues(alpha: 0.55),
      builder: (BuildContext _) => ContactPickerSheet(bridge: bridge, skin: skin),
    );
  }

  @override
  State<ContactPickerSheet> createState() => _ContactPickerSheetState();
}

class _ContactPickerSheetState extends State<ContactPickerSheet> {
  final TextEditingController _query = TextEditingController();
  Timer? _debounce;

  List<({String name, String number})> _results =
      const <({String name, String number})>[];
  bool _searching = false;
  bool _contactsDenied = false;
  bool _opening = true;

  /// Identifies the newest query. A provider answer for "As" that arrives after
  /// the owner has typed "Asha" must be dropped, not painted over the new list.
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    // Asked here, on the first open of the sheet, and never at app start: a
    // contacts prompt before the owner has tried to pick a contact is the kind of
    // permission request people deny on reflex.
    unawaited(_requestContacts());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _requestContacts() async {
    bool granted = false;
    try {
      // Status first: an already-granted permission must not re-prompt, and on
      // Android a request after "don't ask again" resolves instantly to denied,
      // which would otherwise look like the button does nothing.
      granted = (await Permission.contacts.status).isGranted;
      if (!granted) granted = (await Permission.contacts.request()).isGranted;
    } on MissingPluginException {
      // Tests and desktop builds have no permission channel.
      granted = false;
    } on PlatformException {
      granted = false;
    }
    if (!mounted) return;
    setState(() {
      _contactsDenied = !granted;
      _opening = false;
    });
    if (granted) await _search('');
  }

  Future<void> _search(String raw) async {
    final int ticket = ++_ticket;
    setState(() => _searching = true);
    final List<({String name, String number})> found =
        await widget.bridge.searchContacts(raw.trim());
    if (!mounted || ticket != _ticket) return;
    setState(() {
      _results = found;
      _searching = false;
    });
  }

  void _onQueryChanged(String raw) {
    _debounce?.cancel();
    // 250ms: a ten-character name costs one provider query instead of ten, while
    // the list still answers between words rather than after a pause long enough
    // to feel broken.
    _debounce = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(_search(raw)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = widget.skin;
    final double keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final double maxHeight = MediaQuery.sizeOf(context).height * 0.78;
    return SkinScope(
      // Re-provide the palette so Glass, EmptyState and the buttons inside the
      // sheet resolve the same colours as the screen that opened it.
      skin: skin,
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: Glass(
              radius: 26,
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Center(
                    child: Container(
                      width: 38,
                      height: 4,
                      decoration: BoxDecoration(
                        color: skin.line,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          'Choose a contact',
                          style: Typo.title(skin.text, size: 17),
                        ),
                      ),
                      RoundButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Close',
                        onPressed: () => Navigator.of(context).maybePop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _query,
                    style: Typo.body(skin.text, size: 14),
                    onChanged: _onQueryChanged,
                    decoration: const InputDecoration(
                      hintText: 'Search by name or number',
                      prefixIcon: Icon(Icons.search_rounded, size: 18),
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (_results.isEmpty) _emptyState(skin) else _list(skin),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _list(Skin skin) {
    return Flexible(
      child: ListView.builder(
        // Shrink wrapped so one result is one row tall, not a 78%-screen sheet
        // with a single name floating at the top; the ConstrainedBox above still
        // caps it and makes it scroll once the list is long.
        shrinkWrap: true,
        padding: const EdgeInsets.only(top: 4),
        itemCount: _results.length,
        itemBuilder: (BuildContext context, int index) {
          final ({String name, String number}) person = _results[index];
          final String rawName = person.name.trim();
          // An unnamed contact is a number, not a row with a blank title; a
          // literal "null" from the provider is treated the same way.
          final bool hasName =
              rawName.isNotEmpty && rawName.toLowerCase() != 'null';
          final String title = hasName ? rawName : person.number;
          return Semantics(
            button: true,
            label: hasName ? '$rawName, ${person.number}' : person.number,
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () => Navigator.of(context).pop(person),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
                child: Row(
                  children: <Widget>[
                    SenderAvatar(
                      address: title,
                      color: skin.accent2,
                      size: 36,
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Typo.body(
                              skin.text,
                              size: 13.5,
                              weight: FontWeight.w500,
                            ),
                          ),
                          if (hasName)
                            Text(
                              person.number,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Typo.body(skin.textDim, size: 12),
                            ),
                        ],
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 18,
                      color: skin.textFaint,
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _emptyState(Skin skin) {
    // While the first permission answer and the first query are in flight there
    // is nothing truthful to say yet; an empty state that changes its mind twice
    // in half a second reads as a glitch.
    if (_opening || (_searching && _results.isEmpty)) {
      return const SizedBox(height: 110);
    }
    if (_contactsDenied) {
      return EmptyState(
        icon: Icons.person_off_rounded,
        title: 'Allow contacts to pick by name',
        message: 'SMSGrid reads this phone\'s contacts only when you ask it to. '
            'Without the permission, typing the number in the To field still works.',
        action: FilledButton(
          onPressed: _requestContacts,
          child: const Text('Allow contacts'),
        ),
      );
    }
    if (_query.text.trim().isNotEmpty) {
      return EmptyState(
        icon: Icons.search_off_rounded,
        title: 'No contacts match',
        message: 'Nothing on this phone matches "${_query.text.trim()}". '
            'Typing the number in the To field always works.',
      );
    }
    return const EmptyState(
      icon: Icons.contacts_rounded,
      title: 'No contacts on this phone',
      message: 'There is nothing to pick from. '
          'Type a number or shortcode in the To field instead.',
    );
  }
}
