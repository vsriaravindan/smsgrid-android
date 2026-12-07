/// SQLite store for messages, threads and extracted entities.
///
/// The schema mirrors `smsgrid/db.py` so the classifier and extractor ports keep
/// working unchanged and the shape stays familiar. Device messages are keyed by
/// the platform SMS id (so a re-sync is idempotent), and `external_id` is unique
/// to make `INSERT OR IGNORE` safe on repeated imports.
library;

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sql;

import '../core/extract.dart';
import '../core/rules.dart';

const int kSchemaVersion = 1;

class Store {
  Store._(this._db);

  final sql.Database _db;
  sql.Database get db => _db;

  static Future<Store> open({String? path}) async {
    final String dbPath = path ?? p.join(await sql.getDatabasesPath(), 'smsgrid.db');
    final sql.Database db = await sql.openDatabase(
      dbPath,
      version: kSchemaVersion,
      onCreate: _create,
    );
    return Store._(db);
  }

  static Future<void> _create(sql.Database db, int version) async {
    await db.execute('''
      CREATE TABLE threads (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        address     TEXT NOT NULL UNIQUE,
        name        TEXT,
        last_at     INTEGER,
        category    TEXT,
        muted       INTEGER NOT NULL DEFAULT 0,
        archived    INTEGER NOT NULL DEFAULT 0,
        created_at  INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE messages (
        id           INTEGER PRIMARY KEY AUTOINCREMENT,
        external_id  TEXT NOT NULL UNIQUE,
        thread_id    INTEGER NOT NULL,
        sender       TEXT NOT NULL,
        body         TEXT NOT NULL,
        received_at  INTEGER NOT NULL,
        direction    TEXT NOT NULL DEFAULT 'in',
        sim          TEXT,
        category     TEXT NOT NULL DEFAULT 'personal',
        confidence   REAL NOT NULL DEFAULT 0.0,
        starred      INTEGER NOT NULL DEFAULT 0,
        read         INTEGER NOT NULL DEFAULT 0,
        archived     INTEGER NOT NULL DEFAULT 0,
        blocked      INTEGER NOT NULL DEFAULT 0,
        deleted      INTEGER NOT NULL DEFAULT 0,
        raw_meta     TEXT,
        created_at   INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE codes (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id INTEGER NOT NULL,
        code       TEXT NOT NULL,
        purpose    TEXT,
        expires_at INTEGER,
        used       INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE TABLE transactions (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id  INTEGER NOT NULL,
        direction   TEXT,
        amount      REAL,
        currency    TEXT DEFAULT 'INR',
        account     TEXT,
        merchant    TEXT,
        category    TEXT,
        balance     REAL,
        occurred_at INTEGER,
        raw         TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE reminders (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id INTEGER NOT NULL,
        kind       TEXT,
        title      TEXT,
        due_at     INTEGER,
        amount     REAL,
        status     TEXT NOT NULL DEFAULT 'pending',
        notes      TEXT,
        created_at INTEGER
      )
    ''');
    await db.execute('''
      CREATE TABLE deliveries (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id  INTEGER NOT NULL,
        courier     TEXT,
        tracking_id TEXT,
        status      TEXT,
        eta         INTEGER,
        merchant    TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE user_rules (
        id         INTEGER PRIMARY KEY AUTOINCREMENT,
        kind       TEXT NOT NULL DEFAULT 'body',
        pattern    TEXT NOT NULL,
        category   TEXT NOT NULL,
        weight     REAL,
        created_at INTEGER
      )
    ''');
    await db.execute('CREATE INDEX idx_messages_thread ON messages(thread_id)');
    await db.execute('CREATE INDEX idx_messages_received ON messages(received_at DESC)');
    await db.execute('CREATE INDEX idx_messages_category ON messages(category)');
    await db.execute('CREATE INDEX idx_codes_active ON codes(used, expires_at)');
    await db.execute('CREATE INDEX idx_reminders_due ON reminders(status, due_at)');
  }

  // -------------------------------------------------------------------------
  // ingest
  // -------------------------------------------------------------------------

  /// Insert one SMS, classify it and write the extracted entities.
  ///
  /// [externalId] is the platform id, so importing the same message twice is a
  /// no-op. Returns true when a new row was written.
  Future<bool> ingest({
    required String externalId,
    required String sender,
    required String body,
    required int receivedAt,
    required RulesEngine engine,
    String direction = 'in',
    String? sim,
    List<UserRule> userRules = const <UserRule>[],
    String? threadName,
  }) async {
    final List<Map<String, Object?>> existing = await _db.query(
      'messages',
      columns: <String>['id'],
      where: 'external_id = ?',
      whereArgs: <Object?>[externalId],
      limit: 1,
    );
    if (existing.isNotEmpty) return false;

    final Classification classification = engine.classify(sender, body, userRules: userRules);
    final Entities entities = extract(body, category: classification.category, nowMs: receivedAt);
    final int now = DateTime.now().millisecondsSinceEpoch;

    return _db.transaction<bool>((sql.Transaction txn) async {
      final int threadId = await _ensureThread(
        txn,
        address: sender,
        lastAt: receivedAt,
        category: classification.category,
        name: threadName,
        now: now,
      );

      final int messageId = await txn.insert('messages', <String, Object?>{
        'external_id': externalId,
        'thread_id': threadId,
        'sender': sender,
        'body': body,
        'received_at': receivedAt,
        'direction': direction,
        'sim': sim,
        'category': classification.category,
        'confidence': classification.confidence,
        'read': 0,
        'created_at': now,
      });

      for (final CodeEntity code in entities.codes) {
        await txn.insert('codes', <String, Object?>{
          'message_id': messageId,
          'code': code.code,
          'purpose': code.purpose,
          'expires_at': code.expiresAt,
          'used': 0,
        });
      }

      final Transaction? t = entities.transaction;
      if (t != null) {
        await txn.insert('transactions', <String, Object?>{
          'message_id': messageId,
          'direction': t.direction,
          'amount': t.amount,
          'currency': t.currency,
          'account': t.account,
          'merchant': t.merchant,
          'category': t.category,
          'balance': t.balance,
          'occurred_at': t.occurredAt,
          'raw': t.raw,
        });
      }

      final Reminder? r = entities.reminder;
      if (r != null) {
        await txn.insert('reminders', <String, Object?>{
          'message_id': messageId,
          'kind': r.kind,
          'title': r.title,
          'due_at': r.dueAt,
          'amount': r.amount,
          'status': 'pending',
          'notes': r.notes,
          'created_at': now,
        });
      }

      final Delivery? d = entities.delivery;
      if (d != null) {
        await txn.insert('deliveries', <String, Object?>{
          'message_id': messageId,
          'courier': d.courier,
          'tracking_id': d.trackingId,
          'status': d.status,
          'eta': d.eta,
          'merchant': d.merchant,
        });
      }

      return true;
    });
  }

  Future<int> _ensureThread(
    sql.Transaction txn, {
    required String address,
    required int lastAt,
    required String category,
    String? name,
    required int now,
  }) async {
    final List<Map<String, Object?>> rows = await txn.query(
      'threads',
      columns: <String>['id', 'last_at'],
      where: 'address = ?',
      whereArgs: <Object?>[address],
      limit: 1,
    );
    if (rows.isEmpty) {
      return txn.insert('threads', <String, Object?>{
        'address': address,
        'name': name,
        'last_at': lastAt,
        'category': category,
        'created_at': now,
      });
    }
    final int id = rows.first['id']! as int;
    final int previous = (rows.first['last_at'] as int?) ?? 0;
    if (lastAt >= previous) {
      await txn.update(
        'threads',
        <String, Object?>{'last_at': lastAt, 'category': category},
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    }
    return id;
  }

  // -------------------------------------------------------------------------
  // reads
  // -------------------------------------------------------------------------

  Future<int> messageCount() async {
    final List<Map<String, Object?>> rows =
        await _db.rawQuery('SELECT COUNT(*) AS n FROM messages WHERE deleted = 0');
    return (rows.first['n'] as int?) ?? 0;
  }

  Future<List<Map<String, Object?>>> messages({
    String? category,
    bool? unread,
    bool? starred,
    String? search,
    int limit = 200,
  }) async {
    final List<String> where = <String>['m.deleted = 0'];
    final List<Object?> args = <Object?>[];
    if (category != null && category != 'all') {
      where.add('m.category = ?');
      args.add(category);
    }
    if (unread == true) {
      where.add('m.read = 0');
    }
    if (starred == true) {
      where.add('m.starred = 1');
    }
    if (search != null && search.trim().isNotEmpty) {
      where.add('(m.body LIKE ? OR m.sender LIKE ?)');
      final String like = '%${search.trim()}%';
      args.add(like);
      args.add(like);
    }
    args.add(limit);
    return _db.rawQuery('''
      SELECT m.*, t.name AS thread_name
        FROM messages m LEFT JOIN threads t ON t.id = m.thread_id
       WHERE ${where.join(' AND ')}
       ORDER BY m.received_at DESC
       LIMIT ?
    ''', args);
  }

  Future<Map<String, int>> countsByCategory() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT category, COUNT(*) AS n FROM messages WHERE deleted = 0 GROUP BY category',
    );
    final Map<String, int> counts = <String, int>{for (final String c in kCategories) c: 0};
    for (final Map<String, Object?> row in rows) {
      counts[row['category'] as String] = (row['n'] as int?) ?? 0;
    }
    return counts;
  }

  Future<List<Map<String, Object?>>> activeCodes({required int nowMs}) async {
    return _db.query(
      'codes',
      where: 'used = 0 AND (expires_at IS NULL OR expires_at > ?)',
      whereArgs: <Object?>[nowMs],
      orderBy: 'expires_at ASC',
    );
  }

  Future<Map<String, Object?>> ledgerSummary({int? sinceMs}) async {
    final String where = sinceMs != null ? 'occurred_at >= ?' : '1 = 1';
    final List<Object?> args = sinceMs != null ? <Object?>[sinceMs] : <Object?>[];
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT COALESCE(SUM(CASE WHEN direction = 'debit' THEN amount END), 0) AS debit,
             COALESCE(SUM(CASE WHEN direction = 'credit' THEN amount END), 0) AS credit,
             COUNT(*) AS count
        FROM transactions WHERE $where
    ''', args);
    final Map<String, Object?> row = rows.first;
    final double debit = (row['debit'] as num?)?.toDouble() ?? 0;
    final double credit = (row['credit'] as num?)?.toDouble() ?? 0;
    return <String, Object?>{
      'debit': debit,
      'credit': credit,
      'net': credit - debit,
      'count': (row['count'] as int?) ?? 0,
    };
  }

  /// Merchant rollup counting debits only — the "top merchants by spend" list.
  Future<List<Map<String, Object?>>> merchantSpend({int? sinceMs, int limit = 8}) async {
    final String where = sinceMs != null ? 'occurred_at >= ? AND ' : '';
    final List<Object?> args = sinceMs != null ? <Object?>[sinceMs, limit] : <Object?>[limit];
    return _db.rawQuery('''
      SELECT COALESCE(merchant, 'Unknown') AS name,
             COALESCE(SUM(amount), 0) AS amount,
             COUNT(*) AS count
        FROM transactions
       WHERE ${where}direction = 'debit'
       GROUP BY name
       HAVING amount > 0
       ORDER BY amount DESC
       LIMIT ?
    ''', args);
  }

  Future<List<Map<String, Object?>>> transactions({int? sinceMs, int limit = 200}) async {
    final String where = sinceMs != null ? 'WHERE occurred_at >= ?' : '';
    final List<Object?> args = sinceMs != null ? <Object?>[sinceMs, limit] : <Object?>[limit];
    return _db.rawQuery(
      'SELECT * FROM transactions $where ORDER BY occurred_at DESC LIMIT ?',
      args,
    );
  }

  Future<List<Map<String, Object?>>> reminders({bool pendingOnly = true}) async {
    return _db.query(
      'reminders',
      where: pendingOnly ? "status = 'pending'" : null,
      orderBy: 'due_at ASC',
    );
  }

  Future<List<Map<String, Object?>>> deliveries() async {
    return _db.query('deliveries', orderBy: 'id DESC');
  }

  Future<void> markCodeUsed(int id) async {
    await _db.update('codes', <String, Object?>{'used': 1},
        where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> markRead(int messageId) async {
    await _db.update('messages', <String, Object?>{'read': 1},
        where: 'id = ?', whereArgs: <Object?>[messageId]);
  }

  Future<void> setStarred(int messageId, bool starred) async {
    await _db.update('messages', <String, Object?>{'starred': starred ? 1 : 0},
        where: 'id = ?', whereArgs: <Object?>[messageId]);
  }

  Future<void> setReminderStatus(int id, String status) async {
    await _db.update('reminders', <String, Object?>{'status': status},
        where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> snoozeReminder(int id, int untilMs) async {
    await _db.update('reminders', <String, Object?>{'due_at': untilMs, 'status': 'pending'},
        where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> setMessageCategory(int messageId, String category) async {
    await _db.update('messages', <String, Object?>{'category': category, 'confidence': 1.0},
        where: 'id = ?', whereArgs: <Object?>[messageId]);
  }

  /// Move every message in a thread to [category] and learn a sender rule, so a
  /// correction sticks for future messages from that address.
  Future<void> correctThread(int threadId, String category) async {
    await _db.transaction((sql.Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'threads',
        columns: <String>['address'],
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
        limit: 1,
      );
      await txn.update(
        'messages',
        <String, Object?>{'category': category, 'confidence': 1.0},
        where: 'thread_id = ?',
        whereArgs: <Object?>[threadId],
      );
      await txn.update(
        'threads',
        <String, Object?>{'category': category},
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
      );
      if (rows.isNotEmpty) {
        final String address = rows.first['address']! as String;
        await txn.insert('user_rules', <String, Object?>{
          'kind': 'sender',
          'pattern': '^${RegExp.escape(address)}\$',
          'category': category,
          'weight': 9.0,
          'created_at': DateTime.now().millisecondsSinceEpoch,
        });
      }
    });
  }

  Future<List<UserRule>> userRules() async {
    final List<Map<String, Object?>> rows = await _db.query('user_rules', orderBy: 'id DESC');
    final List<UserRule> rules = <UserRule>[];
    for (final Map<String, Object?> row in rows) {
      final UserRule? rule = UserRule.fromMap(row);
      if (rule != null) rules.add(rule);
    }
    return rules;
  }

  Future<void> addUserRule(UserRule rule) async {
    await _db.insert('user_rules', <String, Object?>{
      ...rule.toMap(),
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> deleteUserRule(int id) async {
    await _db.delete('user_rules', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> clearAll() async {
    await _db.transaction((sql.Transaction txn) async {
      for (final String table in <String>[
        'codes', 'transactions', 'reminders', 'deliveries', 'messages', 'threads'
      ]) {
        await txn.delete(table);
      }
    });
  }

  Future<void> close() => _db.close();
}
