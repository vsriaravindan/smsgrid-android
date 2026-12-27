/// SMS message export and import formats — pure Dart, no database or Flutter.
///
/// Three shapes are read:
///
///  * **SMSGrid JSON** — full fidelity and the one this app writes for restoring
///    on another phone: sender, body, timestamp, direction, read/starred, SIM
///    and category.
///  * **SMSGrid CSV** — the same messages in a spreadsheet; quoted RFC 4180
///    fields, UTC ISO timestamps, and importable back into the app.
///  * **SMS Backup & Restore XML** — the widely used `<sms address date type
///    body read .../>` export produced by the Android app of that name, so a
///    phone that already has such a file does not need a second export step.
///
/// A transactions CSV (the Money export) is rejected with a sentence naming the
/// problem instead of silently importing nothing: it has no message body.
library;

import 'dart:convert';

/// Thrown when a chosen file is not a readable SMS export.
class SmsExportFormatException implements Exception {
  const SmsExportFormatException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// One SMS message in a portable export.
class ExportedSms {
  const ExportedSms({
    required this.sender,
    required this.body,
    required this.receivedAt,
    this.direction = 'in',
    this.read = true,
    this.starred = false,
    this.sim,
    this.category,
  });

  final String sender;
  final String body;

  /// Epoch milliseconds.
  final int receivedAt;

  /// `in` or `out`.
  final String direction;
  final bool read;
  final bool starred;
  final String? sim;
  final String? category;

  Map<String, Object?> toJson() => <String, Object?>{
        'sender': sender,
        'body': body,
        'receivedAt': receivedAt,
        'direction': direction,
        'read': read,
        'starred': starred,
        if (sim != null && sim!.isNotEmpty) 'sim': sim,
        if (category != null && category!.isNotEmpty) 'category': category,
      };
}

/// Parsed file plus how many entries were ignored and which format matched.
class SmsImportBundle {
  const SmsImportBundle({
    required this.messages,
    required this.format,
    this.ignored = 0,
  });

  final List<ExportedSms> messages;
  final String format;
  final int ignored;
}

/// A non-reversible id stable across runs and phones, so importing the same
/// file twice is a no-op even when the platform message id is gone.
String smsImportExternalId(ExportedSms m) {
  final String key =
      '${m.direction}\u0000${m.receivedAt}\u0000${m.sender}\u0000${m.body}';
  String fnv(String s, int seed) {
    int hash = seed & 0xffffffff;
    for (final int unit in s.codeUnits) {
      hash ^= unit & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
      hash ^= (unit >> 8) & 0xff;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  final String a = fnv(key, 0x811c9dc5);
  final String b = fnv(key, 0x9e3779b9);
  return 'smsx_${m.direction == 'out' ? 'out' : 'in'}_${m.receivedAt}_$a$b';
}

/// Serialise messages as the SMSGrid JSON export.
String encodeSmsJson(List<ExportedSms> messages, {DateTime? at}) {
  final Map<String, Object?> payload = <String, Object?>{
    'app': 'smsgrid',
    'kind': 'sms-export',
    'version': 1,
    'exportedAt': (at ?? DateTime.now()).toUtc().toIso8601String(),
    'count': messages.length,
    'messages': <Map<String, Object?>>[
      for (final ExportedSms m in messages) m.toJson(),
    ],
  };
  return const JsonEncoder.withIndent('  ').convert(payload);
}

/// Parse the SMSGrid JSON export.
List<ExportedSms> decodeSmsJson(String text) {
  final dynamic raw;
  try {
    raw = jsonDecode(text);
  } catch (_) {
    throw const SmsExportFormatException(
      'This file is not valid SMSGrid JSON. Nothing was imported.',
    );
  }
  if (raw is! Map) {
    throw const SmsExportFormatException(
      'This JSON file is not an SMSGrid message export.',
    );
  }
  if (raw['app'] != 'smsgrid' || raw['kind'] != 'sms-export') {
    throw const SmsExportFormatException(
      'This JSON file is not an SMSGrid message export '
      '(it may be a different app or a backup file).',
    );
  }
  final int version = (raw['version'] as num?)?.toInt() ?? 0;
  if (version < 1 || version > 1) {
    throw SmsExportFormatException(
      version > 1
          ? 'This message export was made by a newer version of SMSGrid. '
              'Update the app to import it.'
          : 'This message export has no readable version.',
    );
  }
  final Object? list = raw['messages'];
  if (list is! List) {
    throw const SmsExportFormatException(
      'This message export has no messages list.',
    );
  }
  final List<ExportedSms> out = <ExportedSms>[];
  for (final Object? item in list) {
    if (item is! Map) continue;
    final String sender = '${item['sender'] ?? ''}';
    final String body = '${item['body'] ?? ''}';
    final int at = (item['receivedAt'] as num?)?.toInt() ??
        int.tryParse('${item['receivedAt'] ?? ''}') ??
        0;
    if (sender.isEmpty && body.isEmpty) continue;
    if (at <= 0) continue;
    final String direction = '${item['direction'] ?? 'in'}';
    out.add(ExportedSms(
      sender: sender,
      body: body,
      receivedAt: at,
      direction: direction == 'out' ? 'out' : 'in',
      read: item['read'] != false && item['read'] != 0 && item['read'] != '0',
      starred: item['starred'] == true || item['starred'] == 1 || item['starred'] == '1',
      sim: item['sim'] is String && '${item['sim']}'.isNotEmpty
          ? '${item['sim']}'
          : null,
      category: item['category'] is String && '${item['category']}'.isNotEmpty
          ? '${item['category']}'
          : null,
    ));
  }
  return out;
}

/// Serialise messages as a readable CSV, quoted per RFC 4180.
String encodeSmsCsv(List<ExportedSms> messages) {
  String esc(String? v) {
    final String s = v ?? '';
    if (s.contains(RegExp(r'[",\r\n]'))) {
      return '"${s.replaceAll('"', '""')}"';
    }
    return s;
  }

  final StringBuffer out = StringBuffer(
    'sender,date,direction,read,starred,sim,category,body\n',
  );
  for (final ExportedSms m in messages) {
    out.writeln(<String>[
      esc(m.sender),
      DateTime.fromMillisecondsSinceEpoch(m.receivedAt, isUtc: true)
          .toIso8601String(),
      esc(m.direction),
      m.read ? '1' : '0',
      m.starred ? '1' : '0',
      esc(m.sim),
      esc(m.category),
      esc(m.body),
    ].join(','));
  }
  return out.toString();
}

/// Parse any supported SMS export, choosing by content rather than extension.
SmsImportBundle parseSmsImport(String text) {
  String normalized = text;
  if (normalized.startsWith('\uFEFF')) normalized = normalized.substring(1);
  final String trimmed = normalized.trimLeft();
  if (trimmed.isEmpty) {
    throw const SmsExportFormatException('That file is empty.');
  }
  if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
    return SmsImportBundle(
      messages: decodeSmsJson(trimmed),
      format: 'SMSGrid JSON',
    );
  }
  if (trimmed.startsWith('<')) {
    final List<String> skipped = <String>[];
    final List<ExportedSms> msgs = decodeSmsBackupXml(trimmed, skipped);
    if (msgs.isEmpty && skipped.isNotEmpty) {
      throw const SmsExportFormatException(
        'That XML file has no readable SMS messages.',
      );
    }
    return SmsImportBundle(
      messages: msgs,
      format: 'SMS Backup & Restore XML',
      ignored: skipped.length,
    );
  }
  // CSV: inspect the header before claiming it is unusable.
  final int nl = normalized.indexOf('\n');
  final String headerLine =
      (nl < 0 ? normalized : normalized.substring(0, nl)).trim().toLowerCase();
  final List<String> header =
      headerLine.split(',').map((String s) => s.trim().replaceAll('"', '')).toList();
  if (header.contains('amount') &&
      header.contains('kind') &&
      header.contains('merchant')) {
    throw const SmsExportFormatException(
      'This is the transactions CSV from Money — it has amounts but no SMS '
      'text. Nothing was imported. Export messages from Export & import '
      'messages instead.',
    );
  }
  if (!header.contains('sender') ||
      !header.contains('date') ||
      !header.contains('body')) {
    throw const SmsExportFormatException(
      'This CSV is not an SMS message export. It needs at least sender, date '
      'and body columns.',
    );
  }
  final List<List<String>> rows = parseCsvRows(normalized);
  if (rows.length < 2) {
    return const SmsImportBundle(
      messages: <ExportedSms>[],
      format: 'SMSGrid CSV',
    );
  }
  final List<String> head =
      rows.first.map((String s) => s.trim().replaceAll('"', '')).toList();
  int col(String name) => head.indexOf(name);
  final int iSender = col('sender');
  final int iDate = col('date');
  final int iBody = col('body');
  final int iDir = col('direction');
  final int iRead = col('read');
  final int iStar = col('starred');
  final int iSim = col('sim');
  final int iCat = col('category');
  final List<ExportedSms> out = <ExportedSms>[];
  for (int i = 1; i < rows.length; i++) {
    final List<String> r = rows[i];
    if (r.every((String c) => c.trim().isEmpty)) continue;
    String at(int i) => i >= 0 && i < r.length ? r[i] : '';
    final int ms = DateTime.tryParse(at(iDate).trim())?.millisecondsSinceEpoch ?? 0;
    if (ms <= 0) continue;
    final String sender = at(iSender);
    final String body = at(iBody);
    if (sender.isEmpty && body.isEmpty) continue;
    final String dir = at(iDir).trim().toLowerCase();
    final String readRaw = at(iRead).trim().toLowerCase();
    final String starRaw = at(iStar).trim().toLowerCase();
    final String sim = at(iSim).trim();
    final String cat = at(iCat).trim();
    out.add(ExportedSms(
      sender: sender,
      body: body,
      receivedAt: ms,
      direction: dir == 'out' || dir == 'sent' ? 'out' : 'in',
      read: readRaw.isEmpty || readRaw == '1' || readRaw == 'true',
      starred: starRaw == '1' || starRaw == 'true',
      sim: sim.isEmpty ? null : sim,
      category: cat.isEmpty ? null : cat,
    ));
  }
  return SmsImportBundle(messages: out, format: 'SMSGrid CSV');
}

/// RFC 4180 CSV rows: quoted fields, doubled quotes, embedded newlines.
List<List<String>> parseCsvRows(String text) {
  final List<List<String>> rows = <List<String>>[];
  List<String> row = <String>[];
  final StringBuffer cell = StringBuffer();
  bool quoted = false;
  for (int i = 0; i < text.length; i++) {
    final String ch = text[i];
    if (quoted) {
      if (ch == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          cell.write('"');
          i++;
        } else {
          quoted = false;
        }
      } else {
        cell.write(ch);
      }
    } else if (ch == '"') {
      quoted = true;
    } else if (ch == ',') {
      row.add(cell.toString());
      cell.clear();
    } else if (ch == '\n') {
      row.add(cell.toString());
      cell.clear();
      if (row.length > 1 || row.first.isNotEmpty) rows.add(row);
      row = <String>[];
    } else if (ch != '\r') {
      cell.write(ch);
    }
  }
  if (cell.isNotEmpty || row.isNotEmpty) {
    row.add(cell.toString());
    rows.add(row);
  }
  return rows;
}

/// Parse the `<sms>` rows of an SMS Backup & Restore XML file.
///
/// This is deliberately a forgiving reader, not a general XML parser: it takes
/// only the `<sms .../>` elements, decodes XML entities, maps `type=2` to sent
/// and everything else to received, and reports skipped elements (MMS, drafts
/// with no timestamp, malformed rows) instead of failing the whole file.
List<ExportedSms> decodeSmsBackupXml(String xml, List<String> skipped) {
  final RegExp tag = RegExp(r'<sms\b([^>]*?)(?:/>|>(.*?)</sms>)',
      caseSensitive: false, dotAll: true);
  final RegExp attr = RegExp(r'''([A-Za-z0-9_:-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')''');
  final List<ExportedSms> out = <ExportedSms>[];
  for (final RegExpMatch m in tag.allMatches(xml)) {
    final Map<String, String> a = <String, String>{};
    for (final RegExpMatch am in attr.allMatches(m.group(1) ?? '')) {
      a[am.group(1)!.toLowerCase()] =
          decodeXmlEntities(am.group(2) ?? am.group(3) ?? '');
    }
    String? body = a['body'];
    if ((body == null || body.isEmpty) && m.group(2) != null) {
      body = decodeXmlEntities(m.group(2)!.trim());
    }
    final String address = a['address'] ?? a['sender'] ?? '';
    final int date = int.tryParse(a['date'] ?? '') ?? 0;
    if (date <= 0 || (address.isEmpty && (body ?? '').isEmpty)) {
      skipped.add('malformed');
      continue;
    }
    final String type = a['type'] ?? '1';
    final bool outbound = type == '2';
    final String readRaw = a['read'] ?? '1';
    final String starredRaw = a['starred'] ?? '0';
    out.add(ExportedSms(
      sender: address,
      body: body ?? '',
      receivedAt: date,
      direction: outbound ? 'out' : 'in',
      read: readRaw == '1' || readRaw == 'true',
      starred: starredRaw == '1' || starredRaw == 'true',
      sim: a['sim'] == null || a['sim']!.isEmpty ? null : a['sim'],
      category: null,
    ));
  }
  return out;
}

/// Decode the five XML entities plus decimal and hex character references.
String decodeXmlEntities(String input) {
  return input.replaceAllMapped(
    RegExp(r'&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);'),
    (Match m) {
      final String e = m.group(1)!;
      switch (e) {
        case 'amp':
          return '&';
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
      }
      if (e.startsWith('#x') || e.startsWith('#X')) {
        final int? cp = int.tryParse(e.substring(2), radix: 16);
        if (cp != null) return String.fromCharCode(cp);
      } else if (e.startsWith('#')) {
        final int? cp = int.tryParse(e.substring(1));
        if (cp != null) return String.fromCharCode(cp);
      }
      return m.group(0)!;
    },
  );
}
