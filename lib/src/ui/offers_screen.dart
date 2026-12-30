/// On-device offers and coupon codes found in promotional SMS. No network, no
/// partner feed: every card points back at the message that carried it.
library;

// ignore_for_file: deprecated_member_use
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../core/offers.dart';
import 'design.dart';
import 'format.dart';
import 'inbox_screen.dart' show MessageDetailScreen;
import 'shell.dart';

class OffersScreen extends StatefulWidget {
  const OffersScreen({super.key, required this.state});
  final AppState state;

  @override
  State<OffersScreen> createState() => _OffersScreenState();
}

class _OffersScreenState extends State<OffersScreen> {
  static const String _dismissedKey = 'dismissed_offers';
  List<OfferSms> _offers = <OfferSms>[];
  Set<String> _dismissed = <String>{};
  String _category = 'all';
  bool _showExpired = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final List<Map<String, Object?>> rows = await widget.state.store.offerMessages();
    final String raw = await widget.state.store.getSetting(_dismissedKey) ?? '[]';
    Set<String> dismissed = <String>{};
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is List) {
        dismissed = <String>{
          for (final dynamic item in decoded) '$item',
        };
      }
    } catch (_) {
      dismissed = <String>{};
    }
    final List<OfferSms> parsed = <OfferSms>[];
    for (final Map<String, Object?> row in rows) {
      final OfferSms? offer = extractOffer(
        messageId: ((row['id'] as num?) ?? 0).toInt(),
        sender: '${row['sender'] ?? ''}',
        body: '${row['body'] ?? ''}',
        receivedAt: ((row['received_at'] as num?) ?? 0).toInt(),
      );
      if (offer != null) parsed.add(offer);
    }
    if (!mounted) return;
    setState(() {
      _offers = parsed;
      _dismissed = dismissed;
      _loading = false;
    });
  }

  Future<void> _hide(OfferSms offer) async {
    final Set<String> next = <String>{..._dismissed, offer.fingerprint};
    setState(() => _dismissed = next);
    await widget.state.store
        .setSetting(_dismissedKey, jsonEncode(next.toList()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: const Text('Offer hidden'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            if (!mounted) return;
            final Set<String> restored = <String>{..._dismissed}
              ..remove(offer.fingerprint);
            await widget.state.store
                .setSetting(_dismissedKey, jsonEncode(restored.toList()));
            await _load();
          },
        ),
      ),
    );
  }

  Future<void> _copyCode(OfferSms offer) async {
    await Clipboard.setData(ClipboardData(text: offer.code));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${offer.code} copied')),
    );
  }

  Future<void> _open(OfferSms offer) async {
    final String? url = offer.url;
    if (url == null || url.isEmpty) return;
    try {
      final Uri uri = Uri.parse(url);
      if (await canLaunchUrl(uri)) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
        return;
      }
    } catch (_) {}
    if (!mounted) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Could not open the link — copied instead')),
    );
  }

  Future<void> _openMessage(OfferSms offer) async {
    final Map<String, Object?>? row =
        await widget.state.store.liveMessage(offer.messageId);
    if (!mounted) return;
    if (row == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That message is no longer in SMSGrid.')),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => MessageDetailScreen(
          state: widget.state,
          message: row,
        ),
      ),
    );
  }

  String _expiryLabel(OfferSms offer, int now) {
    final int? at = offer.expiresAt;
    if (at == null) return 'No expiry printed';
    if (at < now) return 'Expired ${dayLabel(at, nowMs: now)}';
    final DateTime d = DateTime.fromMillisecondsSinceEpoch(at);
    final DateTime today = DateTime.fromMillisecondsSinceEpoch(now);
    final int days = DateTime(d.year, d.month, d.day)
        .difference(DateTime(today.year, today.month, today.day))
        .inDays;
    if (days == 0) return 'Ends today';
    if (days == 1) return 'Ends tomorrow';
    if (days > 1 && days <= 14) return 'Ends in $days days';
    return 'Ends ${absoluteTime(at)}';
  }

  @override
  Widget build(BuildContext context) {
    final Skin skin = SkinScope.of(context);
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<OfferSms> visible = _offers
        .where((OfferSms o) => !_dismissed.contains(o.fingerprint))
        .where((OfferSms o) => _showExpired || !o.isExpired(now))
        .where((OfferSms o) => _category == 'all' || o.category == _category)
        .toList();
    final bool anyOffers = _offers
        .where((OfferSms o) => !_dismissed.contains(o.fingerprint))
        .isNotEmpty;
    return Aurora(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: PageFrame(
          child: Column(
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 12, 4),
                child: Row(
                  children: <Widget>[
                    RoundButton(
                      icon: Icons.arrow_back_rounded,
                      tooltip: 'Back',
                      onPressed: () => Navigator.of(context).maybePop(),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text('Offers & codes',
                              style: Typo.title(skin.text, size: 18)),
                          Text(
                            'Coupon codes found in your promotional SMS',
                            style: Typo.body(skin.textFaint, size: 11.5),
                          ),
                        ],
                      ),
                    ),
                    RoundButton(
                      icon: _showExpired
                          ? Icons.visibility_off_outlined
                          : Icons.history_rounded,
                      tooltip: _showExpired ? 'Hide expired' : 'Show expired',
                      color: _showExpired ? skin.accent : null,
                      onPressed: () => setState(() => _showExpired = !_showExpired),
                    ),
                  ],
                ),
              ),
              SizedBox(
                height: 46,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
                  children: <Widget>[
                    for (final String c in kOfferCategories)
                      Padding(
                        padding: const EdgeInsets.only(right: 7),
                        child: FilterPill(
                          label: offerCategoryLabel(c),
                          selected: _category == c,
                          onTap: () => setState(() => _category = c),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 4),
              Expanded(
                child: _loading
                    ? const Center(child: CircularProgressIndicator(strokeWidth: 2))
                    : visible.isEmpty
                        ? EmptyState(
                            icon: Icons.local_offer_outlined,
                            title: anyOffers ? 'No offers in this view' : 'No offers yet',
                            message: anyOffers
                                ? 'Try another category or show expired offers.'
                                : 'When a promotional SMS carries a coupon code, it appears here — on this phone only.',
                          )
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                            itemCount: visible.length,
                            separatorBuilder: (_, _) => const SizedBox(height: 10),
                            itemBuilder: (BuildContext context, int i) {
                              final OfferSms o = visible[i];
                              final bool expired = o.isExpired(now);
                              return Glass(
                                radius: 18,
                                padding: const EdgeInsets.fromLTRB(14, 12, 10, 12),
                                borderColor: expired
                                    ? null
                                    : skin.accent.withValues(alpha: 0.28),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Row(
                                      children: <Widget>[
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 8, vertical: 3),
                                          decoration: BoxDecoration(
                                            borderRadius: BorderRadius.circular(7),
                                            color: skin.accent.withValues(alpha: 0.12),
                                          ),
                                          child: Text(
                                            o.brand,
                                            style: Typo.body(skin.accent,
                                                size: 10.5, weight: FontWeight.w700),
                                          ),
                                        ),
                                        const SizedBox(width: 7),
                                        Text(
                                          offerCategoryLabel(o.category).toUpperCase(),
                                          style: Typo.label(skin.textFaint, size: 9.5),
                                        ),
                                        const Spacer(),
                                        IconButton(
                                          tooltip: 'Hide offer',
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () => _hide(o),
                                          icon: Icon(Icons.close_rounded,
                                              size: 16, color: skin.textFaint),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      o.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: Typo.body(skin.text, size: 12.5, height: 1.4),
                                    ),
                                    const SizedBox(height: 10),
                                    Row(
                                      children: <Widget>[
                                        InkWell(
                                          borderRadius: BorderRadius.circular(8),
                                          onTap: () => _copyCode(o),
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 10, vertical: 7),
                                            decoration: BoxDecoration(
                                              borderRadius: BorderRadius.circular(8),
                                              border: Border.all(color: skin.accent),
                                              color: skin.accent.withValues(alpha: 0.08),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: <Widget>[
                                                Icon(Icons.content_copy_rounded,
                                                    size: 13, color: skin.accent),
                                                const SizedBox(width: 6),
                                                Text(
                                                  o.code,
                                                  style: Typo.code(skin.accent,
                                                      size: 12.5, weight: FontWeight.w600),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 9),
                                        Expanded(
                                          child: Text(
                                            _expiryLabel(o, now),
                                            style: Typo.body(
                                              expired ? skin.danger : skin.warning,
                                              size: 10.5,
                                              weight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 8),
                                    Row(
                                      children: <Widget>[
                                        TextButton(
                                          onPressed: () => _openMessage(o),
                                          style: TextButton.styleFrom(
                                            visualDensity: VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(
                                                horizontal: 6),
                                          ),
                                          child: Text('View SMS',
                                              style: Typo.body(skin.textDim, size: 11)),
                                        ),
                                        if (o.url != null)
                                          TextButton(
                                            onPressed: () => _open(o),
                                            style: TextButton.styleFrom(
                                              visualDensity: VisualDensity.compact,
                                              padding: const EdgeInsets.symmetric(
                                                  horizontal: 6),
                                            ),
                                            child: Text('Open link',
                                                style: Typo.body(skin.accent, size: 11)),
                                          ),
                                        const Spacer(),
                                        Text(
                                          dayLabel(o.receivedAt, nowMs: now),
                                          style: Typo.body(skin.textFaint, size: 10.5),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
