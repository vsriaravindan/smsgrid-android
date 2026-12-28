/// Links and booking references found inside an SMS body.
///
/// A booking SMS often carries the operator's link and a PNR in the same text.
/// The UI shows the message first and offers those links; opening one copies
/// the PNR so it can be pasted straight into the website that asks for it.
library;

final RegExp _urlRe = RegExp(
  r'''(?:https?://|www\.)[^\s<>"']+''',
  caseSensitive: false,
);

/// Matches the ways Indian travel SMS write a PNR: `PNR:5013063932`,
/// `PNR 5013063932`, `PNR No. 5013063932`, `PNR-4512879032`. Same shape as the
/// reminder extractor so a booking that produced a reminder also yields a PNR
/// for the link prompt.
final RegExp _pnrRe = RegExp(
  r'\b(?:pnr|pnp)\s*(?:no\.?|number)?\s*[-:#.]?\s*([0-9]{8,12}|[A-Z]{2,3}[0-9]{6,8})\b',
  caseSensitive: false,
);

/// Trim trailing punctuation that belongs to the sentence, not the URL
/// ("Visit https://example.com/pnr." ends with a full stop).
const String _trailingPunctuation = '.,;:!?)]}>"\'';

/// Every distinct web link in [body], in the order they appear.
///
/// `www.` links get an `https://` prefix so the launcher can open them; the
/// returned list never contains duplicates.
List<String> extractLinks(String body) {
  final List<String> links = <String>[];
  final Set<String> seen = <String>{};
  for (final RegExpMatch match in _urlRe.allMatches(body)) {
    String raw = match.group(0) ?? '';
    // Stray unicode zero-width characters sit between a URL and its sentence
    // punctuation, so remove them before trimming punctuation.
    raw = raw.replaceAll(RegExp('[\u200B-\u200D\uFEFF]'), '');
    while (raw.isNotEmpty && _trailingPunctuation.contains(raw[raw.length - 1])) {
      raw = raw.substring(0, raw.length - 1);
    }
    if (raw.isEmpty) continue;
    final String url =
        raw.toLowerCase().startsWith('www.') ? 'https://$raw' : raw;
    if (seen.add(url)) links.add(url);
  }
  return links;
}

/// The PNR (or PNP) from [body], uppercased, or null when there is none.
String? extractPnr(String body) {
  final RegExpMatch? match = _pnrRe.firstMatch(body);
  return match?.group(1)?.toUpperCase();
}

/// The public PNR enquiry page, used when a travel message has a PNR but no
/// operator link of its own.
String pnrEnquiryUrl(String pnr) =>
    'https://www.indianrail.gov.in/enquiry/PNR/PnrEnquiry.html?locale=en&inputPnrNo=$pnr';

/// A short label for a link card: the host without `www.`, or the raw link
/// when it cannot be parsed.
String linkHost(String url) {
  final Uri? uri = Uri.tryParse(url);
  final String host = uri?.host ?? '';
  if (host.isEmpty) return url;
  return host.startsWith('www.') ? host.substring(4) : host;
}
