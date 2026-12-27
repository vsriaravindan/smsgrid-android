/// Choosing a recipient from this phone's contacts.
///
/// This is the only place in the app that asks for READ_CONTACTS out loud. The
/// inbox resolves names for numbers it already has, silently, and either works or
/// shows the number — asking there would be a prompt with no visible cause. Here
/// the owner has tapped a person icon, so a permission sheet is the expected
/// answer to their own request.
///
/// The whole contact list is loaded once (3,000+ contacts on the owner's phone)
/// and filtered in Dart as the owner types, so the list is complete, searching
/// matches names *and* numbers, and the A–Z rail at the right edge jumps to the
/// matching letter. Rows are lazy and fixed-height so a large phonebook scrolls
/// smoothly instead of laying out thousands of widgets.
library;

// ignore_for_file: deprecated_member_use
// `package:flutter/material.dart` is deprecated in favour of a successor
// package that is newer than this app's dependency floor; migrating is a
// separate change from this one; suppressing it locally keeps `analyze`
// honest about everything else.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:permission_handler/permission_handler.dart';

import '../data/sms_bridge.dart';
import 'design.dart';
import 'shell.dart';

typedef Contact = ({String name, String number});

/// Fixed row height so `ScrollController.jumpTo` can land on a letter without
/// measuring thousands of rows.
const double kContactRowExtent = 58;

/// The alphabet bucket for a contact: A–Z, or `#` for numbers, symbols and
/// non-Latin names.
String contactLetterOf(Contact person) {
  final String rawName = person.name.trim();
  final bool hasName =
      rawName.isNotEmpty && rawName.toLowerCase() != 'null';
  final String title = (hasName ? rawName : person.number.trim());
  if (title.isEmpty) return '#';
  final String first = title[0].toUpperCase();
  return RegExp(r'^[A-Z]$').hasMatch(first) ? first : '#';
}

String _contactSortTitle(Contact person) {
  final String name = person.name.trim();
  final bool hasName = name.isNotEmpty && name.toLowerCase() != 'null';
  return (hasName ? name : person.number.trim()).toLowerCase();
}

/// Sort A–Z by title, with `#` (numbers and non-Latin names) last.
int compareContacts(Contact a, Contact b) {
  final String la = contactLetterOf(a);
  final String lb = contactLetterOf(b);
  if (la == '#' && lb != '#') return 1;
  if (lb == '#' && la != '#') return -1;
  final int byTitle = _contactSortTitle(a).compareTo(_contactSortTitle(b));
  if (byTitle != 0) return byTitle;
  return a.number.compareTo(b.number);
}

/// Filter contacts by name or number, case-insensitively.
List<Contact> filterContacts(List<Contact> all, String query) {
  final String q = query.trim().toLowerCase();
  if (q.isEmpty) return List<Contact>.of(all);
  final String digits = q.replaceAll(RegExp(r'[^0-9]'), '');
  // A query with letters ("Aarav 01") is a name search; its digits (01) must
  // not also match half the phonebook's phone numbers.
  final bool digitQuery = digits.isNotEmpty && !RegExp(r'[a-z]').hasMatch(q);
  return all.where((Contact p) {
    if (p.name.toLowerCase().contains(q)) return true;
    if (p.number.toLowerCase().contains(q)) return true;
    if (digitQuery &&
        p.number.replaceAll(RegExp(r'[^0-9]'), '').contains(digits)) {
      return true;
    }
    return false;
  }).toList();
}

/// A modal sheet that lists the phone's contacts, searches them, and returns
/// the chosen one.
class ContactPickerSheet extends StatefulWidget {
  const ContactPickerSheet({super.key, required this.bridge, required this.skin});

  /// The one platform call this sheet makes, passed in rather than reached
  /// through [AppState]: a picker needs contacts, not the whole application.
  final SmsBridge bridge;

  /// The palette to paint with.
  ///
  /// Read from the caller instead of `SkinScope.of(context)` because a modal
  /// route is a sibling of the page in the navigator overlay, not a descendant
  /// of the page's [SkinScope] — reading it here would silently fall back to the
  /// dark palette on a light theme.
  final Skin skin;

  /// Open the sheet and return the person the owner tapped, or null if dismissed.
  static Future<Contact?> show(
    BuildContext context, {
    required SmsBridge bridge,
    required Skin skin,
  }) {
    return showModalBottomSheet<Contact>(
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
  final ScrollController _scroll = ScrollController();
  Timer? _letterTimer;

  /// Every phone contact, loaded once and sorted A–Z.
  List<Contact> _all = const <Contact>[];

  /// What the list currently draws (all contacts or the search matches).
  List<Contact> _results = const <Contact>[];

  bool _searching = false;
  bool _contactsDenied = false;
  bool _opening = true;
  String? _activeLetter;

  /// Identifies the newest load; a stale provider answer is dropped, not painted.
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
    _letterTimer?.cancel();
    _query.dispose();
    _scroll.dispose();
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
      if (granted) _searching = true;
    });
    if (granted) await _loadAllContacts();
  }

  /// Load the complete phonebook — no 30-row cap. Filtering happens in Dart so
  /// typing does not re-query the provider for every keystroke.
  Future<void> _loadAllContacts() async {
    final int ticket = ++_ticket;
    List<Contact> found = const <Contact>[];
    try {
      found = await widget.bridge.searchContacts('', limit: 0);
    } catch (_) {
      found = const <Contact>[];
    }
    if (!mounted || ticket != _ticket) return;
    final List<Contact> cleaned = found
        .where((Contact p) =>
            p.name.trim().isNotEmpty || p.number.trim().isNotEmpty)
        .toList()
      ..sort(compareContacts);
    setState(() {
      _all = cleaned;
      _results = filterContacts(cleaned, _query.text);
      _searching = false;
    });
  }

  void _onQueryChanged(String raw) {
    setState(() {
      _results = filterContacts(_all, raw);
      _activeLetter = null;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  List<String> get _letters {
    final List<String> out = <String>[];
    for (final Contact p in _results) {
      final String letter = contactLetterOf(p);
      if (out.isEmpty || out.last != letter) out.add(letter);
    }
    return out;
  }

  void _jumpToLetter(String letter) {
    final int index = _results.indexWhere((Contact p) => contactLetterOf(p) == letter);
    if (index < 0 || !_scroll.hasClients) return;
    final double target =
        (index * kContactRowExtent).clamp(0.0, _scroll.position.maxScrollExtent);
    _scroll.jumpTo(target);
    setState(() => _activeLetter = letter);
    _letterTimer?.cancel();
    _letterTimer = Timer(const Duration(milliseconds: 750), () {
      if (mounted) setState(() => _activeLetter = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = widget.skin;
    final double keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final double maxHeight = MediaQuery.sizeOf(context).height * 0.78;
    final bool loaded = !_opening && !_contactsDenied && !_searching;
    final String countLabel = _query.text.trim().isEmpty
        ? '${_all.length} ${_all.length == 1 ? 'contact' : 'contacts'}'
        : '${_results.length} of ${_all.length}';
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
              padding: const EdgeInsets.fromLTRB(16, 10, 12, 14),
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
                      if (loaded)
                        Padding(
                          padding: const EdgeInsets.only(right: 2),
                          child: Text(
                            countLabel,
                            key: const Key('contact-count'),
                            style: Typo.body(skin.textDim, size: 11.5),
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
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: TextField(
                      controller: _query,
                      style: Typo.body(skin.text, size: 14),
                      onChanged: _onQueryChanged,
                      decoration: const InputDecoration(
                        hintText: 'Search by name or number',
                        prefixIcon: Icon(Icons.search_rounded, size: 18),
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (_results.isEmpty || _opening || _contactsDenied || _searching)
                    _emptyState(skin)
                  else
                    _list(skin),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _list(Skin skin) {
    final List<String> letters = _letters;
    final bool showRail = letters.length > 1 && _results.length > 10;
    return Flexible(
      child: Stack(
        children: <Widget>[
          Padding(
            padding: EdgeInsets.only(right: showRail ? 20 : 4),
            child: ListView.builder(
              controller: _scroll,
              itemExtent: kContactRowExtent,
              padding: const EdgeInsets.only(top: 4, bottom: 6),
              itemCount: _results.length,
              itemBuilder: (BuildContext context, int index) {
                final Contact person = _results[index];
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
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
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
                              mainAxisAlignment: MainAxisAlignment.center,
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
          ),
          if (showRail)
            Positioned(
              right: 0,
              top: 6,
              bottom: 6,
              width: 18,
              child: _AlphabetRail(
                letters: letters,
                active: _activeLetter,
                skin: skin,
                onPick: _jumpToLetter,
              ),
            ),
          if (_activeLetter != null)
            Positioned.fill(
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    width: 54,
                    height: 54,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: skin.surface.withValues(alpha: 0.94),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Neon.cyan.withValues(alpha: 0.65)),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.28),
                          blurRadius: 16,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Text(
                      _activeLetter!,
                      style: Typo.title(Neon.cyan, size: 24),
                    ),
                  ),
                ),
              ),
            ),
        ],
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

/// The A–Z rail on the right edge. Tapping or sliding picks the letter under
/// the finger and jumps the list to its first contact.
class _AlphabetRail extends StatelessWidget {
  const _AlphabetRail({
    required this.letters,
    required this.active,
    required this.skin,
    required this.onPick,
  });

  final List<String> letters;
  final String? active;
  final Skin skin;
  final ValueChanged<String> onPick;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints box) {
        void select(Offset local) {
          if (letters.isEmpty || box.maxHeight <= 0) return;
          final int index = ((local.dy / box.maxHeight) * letters.length)
              .floor()
              .clamp(0, letters.length - 1);
          onPick(letters[index]);
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (TapDownDetails d) => select(d.localPosition),
          onVerticalDragStart: (DragStartDetails d) => select(d.localPosition),
          onVerticalDragUpdate: (DragUpdateDetails d) => select(d.localPosition),
          child: Column(
            children: <Widget>[
              for (final String letter in letters)
                Expanded(
                  child: Center(
                    child: Text(
                      letter,
                      key: Key('alpha-$letter'),
                      style: Typo.body(
                        active == letter ? Neon.cyan : skin.textFaint,
                        size: 9.5,
                        weight: active == letter ? FontWeight.w700 : FontWeight.w600,
                        height: 1,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}
