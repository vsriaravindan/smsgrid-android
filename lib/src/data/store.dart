/// SQLite store for messages, threads and extracted entities.
///
/// The schema mirrors `smsgrid/db.py` so the classifier and extractor ports keep
/// working unchanged, with two deliberate departures that this app needs and the
/// reference never did:
///
///  * `messages.rank_tier` — the inbox ordering, precomputed as a column so it
///    can be indexed. See `core/sort.dart` for the rule and the tests that hold
///    the two encodings together.
///  * a real migration path. Version 1 had `onCreate` and nothing else, so any
///    schema change would have silently wiped a user's inbox on upgrade.
///
/// Device messages are keyed by the platform SMS id (so a re-sync is
/// idempotent), and `external_id` is unique to make repeated imports safe.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sql;

import 'backup_codec.dart';
import '../core/bank_names.dart';
import '../core/bookings.dart';
import '../core/cards.dart';
import '../core/day_bucket.dart';
import '../core/extract.dart';
import '../core/investments.dart';
import '../core/money.dart' show Transaction, extractTransaction, isCashFlow;
import '../core/rules.dart';
import '../core/sender_key.dart';
import 'sms_export.dart';

/// Schema version. Bump this *and* add a branch to [_migrate] for every change.
///
/// v15: travel seat/coach/class/route columns and pending-reminder rebuild.
/// v14: manual money corrections (`transactions.manual`, `excluded`), explicit
/// payment movement ids, card-payment attribution/manual-settle flags, reminder
/// lead times and recurrence, and learned merchant categories.
const int kSchemaVersion = 22;

/// The lookback the account-movement replay reads.
///
/// This is **not** an identity test. It only bounds how far back
/// `_accountWalk()` collects an account's other movements so that a sighting whose
/// balance is explained by a coffee in between can be recognised. It used to be
/// consulted as evidence — two card-payment messages whose instants were closer than
/// this were taken to be one movement — and that is how a payment the bank debited a
/// weekend late was booked twice: ₹6,000 left one account, the tile said ₹12,000 and
/// the card's due was understated by ₹6,000. A clock cannot tell one movement from
/// two; the two sides of the movement can, and that is what decides now.
const int _kPaymentFallbackWindowMs = 24 * 60 * 60 * 1000;

/// The card's statement period when the app has seen one statement or none, in ms.
///
/// The ceiling of the honest range (62 days) rather than a month: a card the parser has
/// only seen one statement for is the ordinary first month after installing, and a
/// 31-day default split a genuine 32-to-40-day-late confirmation into a second payment
/// (QA's one-statement grid: 12 of 56 cells worse than the build before round eight).
/// Too wide only merges balance-less sightings of the same amount, which
/// [_kPaymentOwnsCash] bounds and `card_fold_straddle_test.dart` pins.
const int _kDefaultCardPeriodMs = 5356800000;

/// The shortest period [_kCardPeriodMs] will report. Two statements closer than a week are
/// not a billing cycle: the closest real card cadences are weekly, and a bank that moves a
/// due date across a month end produces a **one-day** gap between two genuine statements
/// (QA's K2). At a day that gap became the window and a two-day confirmation split in two.
const int _kMinCardPeriodMs = 7 * 24 * 60 * 60 * 1000;

/// What a spend total counts: a row whose `kind` is spending, on a live message.
///
/// One constant, used by the category tile, the merchant tile, the drill-down list
/// and the drill-down header. Each of those four used to spell the predicate out for
/// itself, and three of them drifted: the header omitted `kind` entirely and counted
/// credits, so a ₹200 refund turned a ₹500 slice into "₹700 across 2 entries" — and
/// the list under it drew the refund as a payment. A tile, the rows behind it and the
/// total above them are one definition of one number, and the only way to keep them
/// one is to write the predicate once.
///
/// `kind` is the tile's own test and it is the only one needed: a refund is
/// `kind = 'refund'`, a card payment is `kind = 'card_payment'`, and a credit alert
/// is `kind = 'income'`. `direction` is deliberately not part of it — the tile never
/// tested it, and a predicate that is "tile plus a bit" is how the two drifted apart.
const String _kSpendOnly = "t.kind = 'spend' AND COALESCE(t.excluded, 0) = 0";

/// A transaction row the owner has not removed from the passbook.
///
/// "Remove from totals" writes `excluded = 1` instead of deleting the row, so the
/// source SMS and the original parse survive and Undo is one UPDATE. Every query
/// that reads or sums `transactions` applies this predicate in one spelling.
const String _kTxnLive = 'COALESCE(t.excluded, 0) = 0';

/// Whether a card-payment row may be counted by a reader: the tile, the drill-down
/// list, its header and the card's `paid` total.
///
/// One `card_payments` row is one movement, and a movement is money leaving an account.
/// The row that owns that money names the message whose `transactions` row carries it
/// (`cash_message_id`); a row recorded by hand has no message to name and owns its own
/// cash by construction (`message_id IS NULL`).
///
/// A row with a message and **no** cash owner is usually a confirmation the app never
/// saw the debit for — the issuer's "Payment of Rs 60,000 received", which is the only
/// sighting the owner may ever get, and it must keep settling the bill
/// (`card_outstanding_test.dart` pins that). But it is also what a *duplicate* looks
/// like: the bank's debit at T and the issuer's confirmation at T+60h used to book two
/// rows for one movement, so the hero said −6,000 and the tile said 12,000, reading
/// ₹8,000 due on a ₹20,000 bill with ₹6,000 actually paid. The due is the number the
/// owner pays, so a wrong one costs money.
///
/// The two are told apart by the movement, not by a clock: a cash-less row is a
/// duplicate exactly when another row at the same amount, on the same card owns cash
/// close enough to be that movement. If it is the only sighting of its movement, it
/// counts — one payment, one cash row, everywhere, and never two rows for one payment.
///
/// **This is the fold's rule, applied to rows that already exist.** Round eight removed
/// `cycle_key` from `_echoTarget`/`_echoAtAmount` and left it here, so the writer said
/// "same amount, same card, near enough — one movement" while this reader said "only if
/// it was filed under my statement". A confirmation filed under the next bill therefore
/// counted as a second payment: ₹12,000 of "Paid to cards" above a −₹6,000 hero, for one
/// debit. The statement is gone from this test for the same reason it left the fold — it
/// is assigned by the nearest due date, so it moves the identity answer without anything
/// about the money moving — and the distance bound is [_kCardPeriodMs], the very
/// expression [_paymentMatchWindowMs] returns. One definition, so the two cannot drift.
///
/// **Known limitation, and this is the third defect of this shape.** The twin test is an
/// *amount* test, not an identity test, and it can only ever hide a row that owns **no**
/// cash — the first two clauses settle that, so a row backed by a bank debit is counted
/// whatever this subquery says. What it can hide is a *real* movement that was seen from
/// one side only: an issuer's confirmation with no bank alert behind it, or an alert that
/// printed no balance, sitting on a card where an unrelated movement of the same amount
/// owns the cash nearby. Two real ₹5,000 payments two hours apart, one reported by the
/// bank and one only confirmed by the issuer, read as ₹5,000 paid where ₹10,000 left the
/// account — the direction that hurts. No bound repairs it: the two sightings are hours
/// apart, exactly like a genuine confirmation and its debit, so timing cannot tell them
/// apart either. The repair is structural — the writer must record which movement a row
/// belongs to, so that this predicate can read the writer's decision instead of
/// re-deriving one — and that is a schema change, not a fix to squeeze in here.
/// `card_fold_straddle_test.dart` pins the current behaviour and `docs/HANDOFF.md`
/// carries it as an open limitation.
String _kPaymentOwnsCash(String alias) =>
    '($alias.message_id IS NULL'
    ' OR $alias.cash_message_id IS NOT NULL'
    ' OR $alias.movement_id IS NOT NULL'
    ' OR NOT EXISTS (SELECT 1 FROM card_payments __twin'
    '                 WHERE __twin.card_id = $alias.card_id'
    '                   AND __twin.id <> $alias.id'
    '                   AND __twin.cash_message_id IS NOT NULL'
    '                   AND ABS(__twin.amount - $alias.amount) < 0.005'
    '                   AND ABS(__twin.paid_at - $alias.paid_at)'
    '                       <= ${_kCardPeriodMs('$alias.card_id')}))';

/// A stable key for a merchant, used by learned categories.
///
/// Case, punctuation and runs of whitespace are normalised so "Swiggy", "SWIGGY"
/// and "Swiggy  " are the same shop; the rest of the name is kept because two
/// different merchants can share a word.
String merchantKeyOf(String merchant) =>
    merchant.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();

/// One card's statement period in milliseconds, as SQL — the only place the number is
/// stated.
///
/// [card] is an *expression* naming the card id (a column, never a bind parameter: this
/// text is spliced into eight queries that already use `?`, and a placeholder here would
/// shift every argument after it).
///
/// The period is the **most frequent gap between consecutive distinct due dates**, not the
/// shortest. Round eight used the shortest, which is why one bank line revising a due date
/// — the same statement, not a shorter cycle — shrank the window permanently (QA's R1 cut
/// 31 days to 16, H4 to 11, and two statements either side of a month end cut it to a day).
/// A modal gap ignores a single odd row when the card has real history; a tie is settled
/// toward the **larger** gap, because a window that is too narrow splits one real payment
/// (the visible defect) while one that is too wide only merges balance-less sightings of
/// the same amount, and that is the shape [_kPaymentOwnsCash] calls a duplicate — so a
/// ceiling is what keeps it to a quarter. `card_fold_straddle_test.dart` pins that
/// ceiling's cost from both sides.
///
/// Clamped to a week–62 days, and the ceiling is now **reachable**: a period of 45 days
/// gives a 45-day window, a quarterly card gives 62, and neither is crushed back to 31. The
/// floor is a week, not a day, because a bank moving a due date across a month end makes two
/// genuine statements one day apart and there is only one gap to take a mode from — two
/// statements are not a period, and a one-day window split a two-day confirmation.
///
/// With no usable gap (no gap, or only gaps below [_kMinCardPeriodMs]) there is no mode to take
/// and the default is 62 days — the ceiling, because a card the parser has only seen one
/// statement for (the ordinary first month after installing) is exactly where a 31-day default
/// split a genuine 32-to-40-day confirmation into a second payment. Two statements 10 days
/// apart are not a period either, so they give the default rather than a 10-day window.
/// Defect B is the limit of that trade: two balance-less sightings of the same amount on one
/// card within two months cannot be told apart by time at all.
String _kCardPeriodMs(String card) =>
    'MIN($_kDefaultCardPeriodMs, '
    'MAX($_kMinCardPeriodMs, COALESCE(('
    'SELECT g.gap FROM ('
    '  SELECT b.due_at - (SELECT MAX(b2.due_at) FROM card_bills b2'
    '                      WHERE b2.card_id = b.card_id AND b2.due_at < b.due_at) AS gap'
    '    FROM card_bills b'
    '   WHERE b.card_id = $card AND b.due_at IS NOT NULL'
    ') g'
    ' WHERE g.gap >= $_kMinCardPeriodMs'
    ' GROUP BY g.gap'
    ' ORDER BY COUNT(*) DESC, g.gap DESC'
    ' LIMIT 1), $_kDefaultCardPeriodMs)))';

/// How soon an unused code has to expire before it is worth a notification.
///
/// Ten minutes is the shortest lifetime an Indian bank OTP is issued with, so a
/// code inside this window is one the person can still be typing; anything longer
/// is better left in the inbox banner than on the lock screen.
const int kOtpNotifyWindowMs = 10 * 60 * 1000;

/// `user_rules.source` for a rule a block learned, as opposed to one the user
/// wrote. Kept as a constant because two writers set it and one deletes by it.
///
/// Deliberately not `'auto'` or `'manual'`: those are reminder sources, and an
/// un-block that deleted by `'manual'` would take the user's own rules with it.
const String kRuleSourceBlock = 'block';

/// Default page size for the inbox. Big enough to fill a tall screen, small
/// enough that the first frame is not blocked behind a ten-thousand-row query.
const int kDefaultPageSize = 60;

/// How long after departure the Inbox keeps the warm post-journey greeting card
/// (unless the owner dismisses it). Long enough to cover opening the app after
/// an overnight journey; short enough not to become permanent clutter.
const int kJourneyGreetingWindowMs = 48 * 60 * 60 * 1000;

/// Settings key prefix for a journey whose greeting the owner dismissed.
const String kJourneyGreetingDismissedPrefix = 'journey_greeting_dismissed_';

/// Prefix of the settings rows that hold last-rendered Money/Tracker snapshots.
///
/// They live in the existing settings table (no migration, and backups only
/// carry [Store.kBackupSettingKeys], so snapshots never travel in a backup).
/// A snapshot is only a paint shortcut for the next cold start — the screens
/// always re-query right after and replace it, and every wholesale data change
/// clears it.
const String kUiCachePrefix = 'ui_cache_v1:';

/// What a card row's message links say the card is, collected for the v7 fold.
///
/// `keys` is distinct [CardId.key]s, `tails` the non-empty tails among them, and
/// `label` the single name the messages gave the card, if they agreed on one.
/// Keeping all three lets the repair ask "do the messages speak with one voice?"
/// rather than trusting the first message it happens to read.
class _CardEvidence {
  const _CardEvidence({required this.keys, required this.tails, this.label});

  final Set<String> keys;
  final Set<String> tails;
  final String? label;
}

class Store {
  Store._(this._db);

  final sql.Database _db;
  sql.Database get db => _db;

  /// Records the last [ingestMany] could not store, and why.
  ///
  /// One bad record used to discard the entire sweep — every message, every OTP —
  /// because `ingestMany` is a single transaction, and losing the sweep means the
  /// inbox never fills. A record that fails now costs only itself, and it is
  /// reported here rather than swallowed silently.
  final List<String> lastIngestFailures = <String>[];

  static Future<Store> open({
    String? path,
    sql.DatabaseFactory? factory,
  }) async {
    final sql.DatabaseFactory dbFactory = factory ?? sql.databaseFactory;
    final String dbPath =
        path ?? p.join(await dbFactory.getDatabasesPath(), 'smsgrid.db');
    final sql.Database db = await dbFactory.openDatabase(
      dbPath,
      options: sql.OpenDatabaseOptions(
        version: kSchemaVersion,
        onCreate: _create,
        onUpgrade: _migrate,
        onConfigure: (sql.Database db) async {
          // WAL keeps the ingest sweep from blocking a read on the UI thread's
          // database handle. Falls back silently on engines without WAL.
          try {
            await db.execute('PRAGMA journal_mode = WAL');
          } catch (_) {}
          // The foreground app, the background-ingest engine and notification
          // action receivers can hold this database open at the same moment.
          // With SQLite's default zero timeout, the second writer fails at once
          // with SQLITE_BUSY (a dropped ingest, a failed reminder action);
          // waiting up to five seconds turns that into a short pause.
          try {
            await db.rawQuery('PRAGMA busy_timeout = 5000');
          } catch (_) {}
        },
      ),
    );
    return Store._(db);
  }

  // -------------------------------------------------------------------------
  // schema
  // -------------------------------------------------------------------------

  static Future<void> _create(sql.Database db, int version) async {
    // Version 7 adds no columns, so the v6 shape is the current shape. There is
    // nothing to repair on an empty database: the fold in [_applyV7] exists for
    // rows an older build minted, and a fresh install has none.
    //
    // Version 9's column is added the same way rather than by editing the v6
    // literal, so a fresh install and an upgraded one end up with a schema built
    // by the same code. Its backfill finds no rows here and does nothing.
    await createV6Schema(db);
    await _applyV9(db);
    await _applyV10(db);
    await _applyV11(db);
    // v12 adds the sender key and the bank name. Running it here (rather than
    // adding the columns to the v6 literal) is what guarantees a fresh install
    // and a phone that upgraded through every version share one schema; on an
    // empty database its backfill has no rows, so it costs one transaction.
    await _applyV12(db);
    await _applyV14(db);
    await _applyV15(db);
    await _applyV16(db);
    await _applyV17(db);
    await _applyV18(db);
    await _applyV19(db);
    await _applyV20(db);
    await _applyV21(db);
    await _applyV22(db);
  }

  /// Version 1 shape, byte for byte.
  ///
  /// Exposed so `test/store_test.dart` can build a genuine v1 database and prove
  /// the migration preserves rows, instead of asserting against a mock that
  /// cannot disagree with the code under test.
  @visibleForTesting
  static Future<void> createV1Schema(sql.Database db) => _createV1(db);

  /// The version 6 shape, including the card tables.
  ///
  /// Exposed for the same reason as [createV1Schema]: the v7 repair can only be
  /// tested against a database that really holds v6 card rows, because the
  /// evidence it reasons about is the messages those rows point at.
  @visibleForTesting
  static Future<void> createV6Schema(sql.Database db) async {
    await _createV1(db);
    await _applyV2(db);
    await _applyV3(db);
    await _applyV4(db);
    await _applyV5(db);
    await _applyV6(db);
  }

  static Future<void> _createV1(sql.Database db) async {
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
    await db.execute(
      'CREATE INDEX idx_messages_received ON messages(received_at DESC)',
    );
    await db.execute(
      'CREATE INDEX idx_messages_category ON messages(category)',
    );
    await db.execute(
      'CREATE INDEX idx_codes_active ON codes(used, expires_at)',
    );
    await db.execute(
      'CREATE INDEX idx_reminders_due ON reminders(status, due_at)',
    );
    // Entity tables are joined per message by every enriched read; without these
    // the inbox becomes one full table scan per visible row.
    await db.execute('CREATE INDEX idx_codes_message ON codes(message_id)');
    await db.execute(
      'CREATE INDEX idx_reminders_message ON reminders(message_id)',
    );
    await db.execute(
      'CREATE INDEX idx_deliveries_message ON deliveries(message_id)',
    );
    await db.execute(
      'CREATE INDEX idx_transactions_message ON transactions(message_id)',
    );
  }

  /// Version 2: the rank column, the reminder dedupe keys, and a settings table.
  static Future<void> _applyV2(sql.Database db) async {
    await db.execute(
      'ALTER TABLE messages ADD COLUMN rank_tier INTEGER NOT NULL DEFAULT 3',
    );
    // Blocking used to write to a column that did not exist.
    await db.execute(
      'ALTER TABLE threads ADD COLUMN blocked INTEGER NOT NULL DEFAULT 0',
    );
    await db.execute('ALTER TABLE reminders ADD COLUMN fingerprint TEXT');
    await db.execute('ALTER TABLE reminders ADD COLUMN issuer TEXT');
    await db.execute('ALTER TABLE reminders ADD COLUMN paid_at INTEGER');
    await db.execute(
      "ALTER TABLE reminders ADD COLUMN source TEXT NOT NULL DEFAULT 'auto'",
    );
    await db.execute('ALTER TABLE reminders ADD COLUMN notify_at INTEGER');
    await db.execute('''
      CREATE TABLE settings (
        key   TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_messages_rank ON messages(rank_tier, received_at DESC)',
    );
    await db.execute(
      'CREATE INDEX idx_reminders_fingerprint ON reminders(fingerprint)',
    );
  }

  /// Version 3: an index for the query the inbox actually runs.
  ///
  /// Every list query filters `deleted = 0` and orders by `rank_tier,
  /// received_at DESC`, and none of the existing indexes covered that prefix.
  /// `IF NOT EXISTS` because v1.1.0 shipped at version 2 and this must be a no-op
  /// on a database that already has it.
  static Future<void> _applyV3(sql.Database db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_messages_live_rank '
      'ON messages(deleted, rank_tier, received_at DESC)',
    );
  }

  /// Version 4: the money model.
  ///
  /// A credit-card spend is not the same object as an account debit, and an
  /// available limit is not a balance. Version 1 could only store an amount, a
  /// direction and one `balance` column, so "Avl Lmt" and "Avl Bal" landed in the
  /// same field and the ledger added a card's remaining limit to its spending.
  /// Content identity, so a message seen twice under two id schemes is stored once.
  /// Version 6: credit-card cycles.
  ///
  /// `cycle_key` is the whole trick. Several merchants send "your ICICI card is
  /// due for 60,000" in the same month; a bill is identified by the card *and*
  /// the cycle, so the second and third messages update one row instead of adding
  /// three. `dedupe_key` does the same job for repayments, where the bank's debit
  /// and the card's credit are one payment seen twice.
  static Future<void> _applyV6(sql.Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cards (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        issuer TEXT NOT NULL,
        last4 TEXT,
        label TEXT,
        cycle_day INTEGER,
        created_at INTEGER NOT NULL,
        UNIQUE(issuer, last4)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS card_bills (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        card_id INTEGER NOT NULL,
        cycle_key TEXT NOT NULL,
        due_amount REAL NOT NULL,
        minimum_due REAL,
        due_at INTEGER,
        statement_at INTEGER,
        message_id INTEGER,
        updated_at INTEGER NOT NULL,
        UNIQUE(card_id, cycle_key)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS card_payments (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        card_id INTEGER NOT NULL,
        cycle_key TEXT NOT NULL,
        amount REAL NOT NULL,
        paid_at INTEGER NOT NULL,
        source TEXT NOT NULL,
        dedupe_key TEXT NOT NULL,
        message_id INTEGER,
        UNIQUE(card_id, dedupe_key)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_card_bills_cycle ON card_bills(card_id, cycle_key)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_card_payments_at ON card_payments(card_id, paid_at)',
    );
  }

  static Future<void> _applyV5(sql.Database db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_messages_content '
      'ON messages(sender, received_at)',
    );
  }

  static Future<void> _applyV4(sql.Database db) async {
    await db.execute(
      "ALTER TABLE transactions ADD COLUMN kind TEXT NOT NULL DEFAULT 'spend'",
    );
    await db.execute("ALTER TABLE transactions ADD COLUMN instrument TEXT");
    await db.execute('ALTER TABLE transactions ADD COLUMN method TEXT');
    await db.execute(
      'ALTER TABLE transactions ADD COLUMN available_limit REAL',
    );
    await db.execute('ALTER TABLE transactions ADD COLUMN due_amount REAL');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_transactions_kind ON transactions(kind, occurred_at)',
    );
  }

  // ---------------------------------------------------------------------------
  // version 7: one card row per card
  // ---------------------------------------------------------------------------

  /// Version 7: fold fragmented credit-card rows onto the card their own
  /// messages name.
  ///
  /// Older builds read a card's four-digit tail from *any* number in the SMS, so
  /// a bank account number minted a phantom card beside the real one. The rows
  /// that were minted still point at the message that created them, and that
  /// text says which card the row was always meant to be — so the repair uses
  /// the evidence, never the issuer alone. The owner really holds two ICICI
  /// cards (XX5005 Amazon Pay and XX2000 Coral), and a merge on issuer would
  /// silently move one card's debt onto the other.
  ///
  /// The fix is idempotent: it only ever removes rows it has reasoned about
  /// (merged or empty), so a second run finds nothing left to do.
  static Future<void> _applyV7(sql.Database db) async {
    await db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> cards = await txn.query(
        'cards',
        columns: <String>['id'],
        orderBy: 'id ASC',
      );
      for (final Map<String, Object?> card in cards) {
        final int id = (card['id']! as num).toInt();
        // Re-read every row: an earlier fold in this loop may have consumed it.
        final Map<String, Object?>? source = await _cardById(txn, id);
        if (source == null) continue;
        final String issuer = source['issuer']! as String;
        final _CardEvidence evidence = await _evidenceFor(txn, id, issuer);
        final int? target = await _mergeTargetFor(txn, source, evidence);
        if (target == null || target == id) continue;
        await _foldInto(
          txn,
          source: source,
          targetId: target,
          evidence: evidence,
        );
      }

      // Empty rows *last*: the genuine card a phantom folds into may itself
      // hold no bills yet, and deleting it first would leave the phantom with
      // nowhere to go. Once the fold has run, a row still holding nothing is
      // residue — `ensureCard` is reachable only from the bill and payment
      // inserts, so a card that was ever used has data.
      await _deleteEmptyCards(txn);
    });
  }

  /// Repairs card rows created by pre-v7 builds. Exposed for the idempotence
  /// test: the version bump guarantees one run, and this proves a second run
  /// cannot move anything.
  @visibleForTesting
  static Future<void> repairCardsV7(sql.Database db) => _applyV7(db);

  /// Remove card rows that hold no bill and no payment.
  ///
  /// Deliberately narrow. A row with data is evidence of a card and is never
  /// deleted here; only a row that could not be displayed as anything but an
  /// empty tile goes, and that is exactly a row with zero of both.
  static Future<void> _deleteEmptyCards(sql.DatabaseExecutor db) async {
    await db.rawDelete('''
      DELETE FROM cards
       WHERE id NOT IN (SELECT card_id FROM card_bills)
         AND id NOT IN (SELECT card_id FROM card_payments)
    ''');
  }

  static Future<Map<String, Object?>?> _cardById(
    sql.DatabaseExecutor db,
    int id,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      'cards',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  static Future<int?> _cardIdFor(
    sql.DatabaseExecutor db,
    String issuer,
    String last4,
  ) async {
    final List<Map<String, Object?>> rows = await db.query(
      'cards',
      columns: <String>['id'],
      // COALESCE because `last4` is nullable and SQLite's UNIQUE treats two
      // NULLs as distinct, so a NULL row and an '' row can both exist.
      where: "issuer = ? AND COALESCE(last4, '') = ?",
      whereArgs: <Object?>[issuer, last4],
      orderBy: 'id ASC',
      limit: 1,
    );
    return rows.isEmpty ? null : (rows.first['id']! as num).toInt();
  }

  /// What a card row's own message links say the card is.
  ///
  /// The stored `last4` cannot settle this — it is the value the old build got
  /// wrong — so only the text of the messages the row's bills and payments
  /// point at is allowed to overrule it.
  static Future<_CardEvidence> _evidenceFor(
    sql.DatabaseExecutor db,
    int cardId,
    String issuer,
  ) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      '''
      SELECT DISTINCT m.body AS body
        FROM messages m
       WHERE m.id IN (
             SELECT message_id FROM card_bills
              WHERE card_id = ? AND message_id IS NOT NULL
             UNION
             SELECT message_id FROM card_payments
              WHERE card_id = ? AND message_id IS NOT NULL
           )
    ''',
      <Object?>[cardId, cardId],
    );

    final Set<String> keys = <String>{};
    final Set<String> tails = <String>{};
    final Set<String> labels = <String>{};
    for (final Map<String, Object?> row in rows) {
      final String? body = row['body'] as String?;
      if (body == null) continue;
      final CardId? seen = cardOf(body);
      // A message about a different issuer in this row is noise: it cannot name
      // this card, so it must not be allowed to choose a merge target.
      if (seen == null || seen.issuer != issuer) continue;
      keys.add(seen.key);
      final String? tail = seen.last4;
      if (tail != null && tail.isNotEmpty) tails.add(tail);
      final String? label = seen.label;
      if (label != null) labels.add(label);
    }
    return _CardEvidence(
      keys: keys,
      tails: tails,
      label: labels.length == 1 ? labels.single : null,
    );
  }

  /// Where this row belongs, or null when the evidence cannot justify a move.
  static Future<int?> _mergeTargetFor(
    sql.DatabaseExecutor db,
    Map<String, Object?> source,
    _CardEvidence evidence,
  ) async {
    final String issuer = source['issuer']! as String;
    final String? last4 = source['last4'] as String?;
    final bool hasTail = last4 != null && last4.isNotEmpty;

    if (hasTail) {
      // A tailed row is presumed genuine — two of the owner's ICICI cards share
      // an issuer and differ only here. It is demoted to a phantom only when
      // *every* piece of its evidence names one other tail that already has a
      // row: the row says 3202, all of its messages say 5005.
      if (evidence.keys.length != 1 || evidence.tails.length != 1) return null;
      final String derived = evidence.tails.single;
      if (derived == last4) return null;
      return _cardIdFor(db, issuer, derived);
    }

    if (evidence.tails.length > 1) {
      // The row's messages disagree about which card it is, so no target can be
      // chosen without guessing. Leave it alone.
      return null;
    }
    if (evidence.tails.length == 1) {
      // A numberless row whose messages name one tail *is* that card. Create the
      // row if the messages are the first mention of it.
      final String derived = evidence.tails.single;
      final int? existing = await _cardIdFor(db, issuer, derived);
      if (existing != null) return existing;
      return _insertCard(
        db,
        issuer: issuer,
        last4: derived,
        label: evidence.label,
      );
    }

    // No tail anywhere in the evidence. One tailed card at this issuer is the
    // only card it could belong to; two or more make a numberless alert
    // unattributable — the owner's two ICICI cards — and guessing would move
    // one card's bill onto the other. Leave it where it is. Empty rows are not
    // counted: they are residue deleted below, and counting one would make a
    // second run of this repair merge what the first run left alone.
    final List<Map<String, Object?>> tailed = await db.query(
      'cards',
      columns: <String>['id'],
      where:
          "issuer = ? AND COALESCE(last4, '') <> ''"
          ' AND (EXISTS (SELECT 1 FROM card_bills b WHERE b.card_id = cards.id)'
          ' OR EXISTS (SELECT 1 FROM card_payments p WHERE p.card_id = cards.id))',
      whereArgs: <Object?>[issuer],
      orderBy: 'id ASC',
    );
    return tailed.length == 1 ? (tailed.single['id']! as num).toInt() : null;
  }

  static Future<int> _insertCard(
    sql.DatabaseExecutor db, {
    required String issuer,
    required String last4,
    String? label,
  }) {
    return db.insert('cards', <String, Object?>{
      'issuer': issuer,
      'last4': last4,
      'label': label,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Move every bill, payment and piece of metadata from one card row to
  /// another, then delete the source.
  static Future<void> _foldInto(
    sql.DatabaseExecutor db, {
    required Map<String, Object?> source,
    required int targetId,
    required _CardEvidence evidence,
  }) async {
    final int sourceId = (source['id']! as num).toInt();
    if (sourceId == targetId) return;
    final Map<String, Object?>? target = await _cardById(db, targetId);
    if (target == null) return;

    // Copy what the phantom row may be the only one to know: the billing day it
    // learned from a due date, and a name the target lacks.
    final Object? targetCycleDay = target['cycle_day'];
    final Object? sourceCycleDay = source['cycle_day'];
    final String? targetLabel = target['label'] as String?;
    final String? sourceLabel = (source['label'] as String?) ?? evidence.label;
    final Map<String, Object?> patch = <String, Object?>{};
    if (targetCycleDay == null && sourceCycleDay != null) {
      patch['cycle_day'] = sourceCycleDay;
    }
    if (targetLabel == null && sourceLabel != null) {
      patch['label'] = sourceLabel;
    }
    if (patch.isNotEmpty) {
      await db.update(
        'cards',
        patch,
        where: 'id = ?',
        whereArgs: <Object?>[targetId],
      );
    }

    await _moveBills(db, from: sourceId, to: targetId);

    // A moved repayment keeps its own key shape. The card id is baked into it, so
    // the old one would still name the card that is about to be deleted.
    await _movePayments(db, from: sourceId, to: targetId);

    await db.delete('cards', where: 'id = ?', whereArgs: <Object?>[sourceId]);
  }

  /// Re-point bills, keeping one row per (card, cycle).
  static Future<void> _moveBills(
    sql.DatabaseExecutor db, {
    required int from,
    required int to,
  }) async {
    final List<Map<String, Object?>> bills = await db.query(
      'card_bills',
      columns: <String>['id', 'cycle_key', 'due_amount', 'updated_at'],
      where: 'card_id = ?',
      whereArgs: <Object?>[from],
    );
    for (final Map<String, Object?> bill in bills) {
      final int billId = (bill['id']! as num).toInt();
      final String cycle = bill['cycle_key']! as String;
      final List<Map<String, Object?>> existing = await db.query(
        'card_bills',
        columns: <String>['id', 'due_amount', 'updated_at'],
        where: 'card_id = ? AND cycle_key = ?',
        whereArgs: <Object?>[to, cycle],
        limit: 1,
      );
      if (existing.isEmpty) {
        await db.update(
          'card_bills',
          <String, Object?>{'card_id': to},
          where: 'id = ?',
          whereArgs: <Object?>[billId],
        );
        continue;
      }
      if (_billWins(bill, existing.first)) {
        // The target's copy is stale: drop it, then move the newer row over.
        await db.delete(
          'card_bills',
          where: 'id = ?',
          whereArgs: <Object?>[existing.first['id']],
        );
        await db.update(
          'card_bills',
          <String, Object?>{'card_id': to},
          where: 'id = ?',
          whereArgs: <Object?>[billId],
        );
      } else {
        await db.delete(
          'card_bills',
          where: 'id = ?',
          whereArgs: <Object?>[billId],
        );
      }
    }
  }

  /// Whether [candidate] should replace [incumbent] for one (card, cycle).
  ///
  /// Newer `updated_at` wins; the due amount breaks a tie because two
  /// announcements of one bill can share a millisecond.
  static bool _billWins(
    Map<String, Object?> candidate,
    Map<String, Object?> incumbent,
  ) {
    final int candidateAt = (candidate['updated_at'] as num?)?.toInt() ?? 0;
    final int incumbentAt = (incumbent['updated_at'] as num?)?.toInt() ?? 0;
    if (candidateAt != incumbentAt) return candidateAt > incumbentAt;
    final double candidateDue =
        (candidate['due_amount'] as num?)?.toDouble() ?? 0;
    final double incumbentDue =
        (incumbent['due_amount'] as num?)?.toDouble() ?? 0;
    return candidateDue > incumbentDue;
  }

  /// Re-point payments and rewrite their dedupe keys for the target card.
  static Future<void> _movePayments(
    sql.DatabaseExecutor db, {
    required int from,
    required int to,
  }) async {
    final List<Map<String, Object?>> payments = await db.query(
      'card_payments',
      columns: <String>['id', 'amount', 'paid_at', 'message_id'],
      where: 'card_id = ?',
      whereArgs: <Object?>[from],
    );
    for (final Map<String, Object?> payment in payments) {
      final int paymentId = (payment['id']! as num).toInt();
      final double amount = (payment['amount']! as num).toDouble();
      final int paidAt = (payment['paid_at']! as num).toInt();
      final int? messageId = (payment['message_id'] as num?)?.toInt();
      // Same shape `recordCardPayment` writes, so a moved row keeps a key that can
      // still only collide with itself.
      final String key = paymentKeyOf(to, amount, paidAt, messageId);
      // The duplicate is recognised by the movement, not by the key string. The row
      // already on the target was written under the *old* key format, so comparing
      // strings stopped catching it the day the key changed — and the same ₹500
      // payment counted twice on one card.
      final List<Map<String, Object?>> existing = await db.rawQuery(
        'SELECT id FROM card_payments '
        ' WHERE card_id = ? AND ABS(amount - ?) < 0.005 AND paid_at = ? AND id != ? '
        ' LIMIT 1',
        <Object?>[to, amount, paidAt, paymentId],
      );
      if (existing.isNotEmpty) {
        // The same repayment is already on the target; the moved copy is the
        // duplicate.
        await db.delete(
          'card_payments',
          where: 'id = ?',
          whereArgs: <Object?>[paymentId],
        );
        continue;
      }
      await db.update(
        'card_payments',
        <String, Object?>{'card_id': to, 'dedupe_key': key},
        where: 'id = ?',
        whereArgs: <Object?>[paymentId],
      );
    }
  }

  /// The cycle a repayment should be filed under: the bill it is paying.
  ///
  /// A bill is identified by the month its due date falls in. A payment can
  /// arrive before that date or up to a fortnight after; both pay the same bill.
  /// Falls back to the payment's own month when no bill is close enough, because
  /// a payment that arrives before any statement still needs a row.
  static Future<String> _paymentCycleFor(
    sql.DatabaseExecutor db,
    int cardId,
    int paidAt,
  ) async {
    const int day = 86400000;
    final List<Map<String, Object?>> bills = await db.rawQuery(
      '''
      SELECT cycle_key, due_at
        FROM card_bills
       WHERE card_id = ? AND due_at IS NOT NULL
         AND due_at BETWEEN ? AND ?
       ORDER BY ABS(due_at - ?) ASC
       LIMIT 1
      ''',
      <Object?>[cardId, paidAt - 45 * day, paidAt + 15 * day, paidAt],
    );
    if (bills.isEmpty) return cycleKeyOf(paidAt);
    return bills.first['cycle_key']! as String;
  }

  /// Version 8: file every repayment under the bill it actually paid.
  ///
  /// Version 7 left repayments keyed by the month the money left the account.
  /// Paying a December bill on 2 January therefore never touched the December
  /// bill, and the card showed a settled debt as outstanding forever. The repair
  /// is arithmetic on data already stored — no bill is created or deleted.
  static Future<void> _applyV8(sql.Database db) async {
    await db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> payments = await txn.query(
        'card_payments',
        columns: <String>['id', 'card_id', 'paid_at', 'cycle_key'],
      );
      for (final Map<String, Object?> payment in payments) {
        final int id = (payment['id']! as num).toInt();
        final int cardId = (payment['card_id']! as num).toInt();
        final int paidAt = (payment['paid_at']! as num).toInt();
        final String cycle = await _paymentCycleFor(txn, cardId, paidAt);
        if (payment['cycle_key'] == cycle) continue;
        await txn.update(
          'card_payments',
          <String, Object?>{'cycle_key': cycle},
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }
    });
  }

  /// Version 9: whether a money event moved money through a bank account.
  ///
  /// `ledgerSummary()` computed `net = credit - debit` over `kind = 'spend'` rows
  /// only, so a card bill payment, a loan instalment and an ATM withdrawal — the
  /// three largest things that happen to a bank balance — never reached it, and
  /// the Money tab printed a wrong "net" beside a correct breakdown.
  ///
  /// No formula over the columns that already exist can fix that. Both halves of
  /// one card payment are stored identically (`card_payment | credit_card |
  /// debit | 6000`): the bank's "Rs 6,000 debited from A/c XX4321 towards credit
  /// card payment" reads as a *card* event because `instrumentOf` returns
  /// `credit_card` on its first test whenever the body says "credit card". Only
  /// the message text tells them apart, so the answer is materialised as a column
  /// and the text is read once, here, for the rows already on the phone.
  static Future<void> _applyV9(sql.Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(transactions)',
    );
    final bool hasColumn = columns.any(
      (Map<String, Object?> c) => c['name'] == 'cash_flow',
    );
    if (!hasColumn) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1',
      );
    }

    // Backfill from the source SMS. Reading `raw` would be tempting and wrong:
    // `raw` is the parser's own 500-character copy, and a row written by a
    // version that never populated it is indistinguishable from a real empty
    // body. The message is the truth the row came from.
    await db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.rawQuery('''
        SELECT t.id AS id, m.body AS body
          FROM transactions t
          JOIN messages m ON m.id = t.message_id
      ''');
      final List<int> cardSide = <int>[];
      for (final Map<String, Object?> row in rows) {
        final String? body = row['body'] as String?;
        // An orphan row has no message to read. Leave it at the default: money
        // that cannot be attributed is treated as bank-side, never hidden.
        if (body == null) continue;
        if (!isCashFlow(body)) cardSide.add((row['id']! as num).toInt());
      }
      const int chunk = 400;
      for (int start = 0; start < cardSide.length; start += chunk) {
        final List<int> slice = cardSide.sublist(
          start,
          start + chunk > cardSide.length ? cardSide.length : start + chunk,
        );
        await txn.rawUpdate(
          'UPDATE transactions SET cash_flow = 0 '
          'WHERE id IN (${List<String>.filled(slice.length, '?').join(',')})',
          slice,
        );
      }
    });
  }

  /// Version 10: remember which rule a block learned, so unblocking can undo it.
  ///
  /// `blockThread` writes a `user_rules` row so the classifier keeps calling that
  /// sender spam forever — but nothing recorded *why* the rule existed, so there
  /// was no safe way to remove it. A rule the user wrote by hand in Settings and a
  /// rule a block minted look identical, and deleting the wrong one silently
  /// un-does a decision the user made deliberately.
  ///
  /// `source` is the marker, and its values are deliberately disjoint from the
  /// ones reminders use (`'auto'`, `'manual'`): `'block'` means a block created
  /// this rule, both by [blockThread] and by the correction path that sets a
  /// sender's category to spam. `unblockThread` deletes only `'block'` rows.
  ///
  /// Existing rows stay NULL: a rule that predates this column cannot be
  /// attributed, and guessing would delete a hand-written rule. NULL is therefore
  /// read as "not learned by a block", which keeps those rows.
  static Future<void> _applyV10(sql.Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(user_rules)',
    );
    final bool hasColumn = columns.any(
      (Map<String, Object?> c) => c['name'] == 'source',
    );
    if (!hasColumn) {
      await db.execute('ALTER TABLE user_rules ADD COLUMN source TEXT');
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_user_rules_source ON user_rules(source)',
    );
  }

  static Future<void> _applyV11(sql.Database db) async {
    final List<Map<String, Object?>> columns = await db.rawQuery(
      'PRAGMA table_info(card_payments)',
    );
    bool has(String name) =>
        columns.any((Map<String, Object?> c) => c['name'] == name);

    // This migration reads `transactions.cash_flow` to tell the bank's debit from the
    // issuer's confirmation, so the column has to exist before it is read. v9 added
    // it, and any database old enough to reach here through v9 has it — but a
    // migration that depends on another migration's column is the kind of assumption
    // that breaks on a database restored from a partial backup, and the cost of
    // checking is one PRAGMA. A row whose flag cannot be read is treated as bank-side,
    // which is what v9 decided for an unattributable row.
    final List<Map<String, Object?>> txnColumns = await db.rawQuery(
      'PRAGMA table_info(transactions)',
    );
    if (!txnColumns.any((Map<String, Object?> c) => c['name'] == 'cash_flow')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN cash_flow INTEGER NOT NULL DEFAULT 1',
      );
    }

    // The bank's printed balance travels with the *movement*, not with the message
    // that happened to arrive first.
    //
    // The fold compared the incoming balance against the balance of the candidate
    // row's own message. The issuer's confirmation prints no balance, so when it
    // landed first the row carried none — and every later debit of the same amount
    // for the next 24 hours folded into it, however different its balance. That is
    // the ordinary morning order (issuer batch at 08:00, bank debit later), so the
    // Money screen lost a real ₹6,000 on a normal day.
    //
    // Storing it here means the first side's evidence survives the second side's
    // arrival, and a row whose message is later hidden keeps the number that
    // decided the fold. `cash_*` is the account-side movement: the balance, its
    // account, and when the money actually left. The tile and the hero both window
    // on that one instant, so one payment can no longer sit inside one window and
    // outside the other.
    if (!has('balance')) {
      await db.execute('ALTER TABLE card_payments ADD COLUMN balance REAL');
    }
    if (!has('balance_account')) {
      await db.execute(
        'ALTER TABLE card_payments ADD COLUMN balance_account TEXT',
      );
    }
    if (!has('cash_at')) {
      await db.execute('ALTER TABLE card_payments ADD COLUMN cash_at INTEGER');
    }
    if (!has('cash_message_id')) {
      await db.execute(
        'ALTER TABLE card_payments ADD COLUMN cash_message_id INTEGER',
      );
    }

    // The backfill spans several statements and needs the message text to decide
    // whether a sighting is a card payment at all, so it runs in Dart rather than as
    // one UPDATE with a guess in it.
    //
    // A row's own message is not necessarily the sighting that carries the evidence.
    // 1.6.x created the row from whichever side arrived first, and the ordinary
    // morning order is the issuer's confirmation at 08:00 and the bank's debit in the
    // afternoon — so the row points at a message that prints no balance and no
    // account, while the ₹44,000 sits on a *different* message in the same database.
    // Reading only the row's own message left `balance = NULL`, and the next real
    // ₹6,000 of the same amount then folded into it: the upgrade kept exactly the bug
    // it was written to repair. So: take the best evidence for this movement from any
    // sighting of it at this amount within the fold window, preferring the row's own
    // message and a sighting that actually printed a balance, and take the cash
    // instant from the account side only.
    //
    // The window is the fold's own documented fallback ([_kPaymentFallbackWindowMs]):
    // a sighting further away than that cannot be the same movement by any rule this
    // app applies, and borrowing its balance would invent evidence.
    await _backfillPaymentEvidence(db);
    // The card-side sighting must not also move the money now that one message owns
    // it, and `cash_flow` is the only copy of that answer. No re-zeroing is needed
    // here: an older build already wrote `cash_flow` from `isCashFlow`, which is
    // false for a card-side confirmation by construction, so the flag and
    // `cash_message_id` agree once the owner above is chosen from the account side.
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_card_payments_cash ON card_payments(card_id, cash_at)',
    );
  }

  /// Give every pre-existing `card_payments` row the evidence its movement actually
  /// left in the database.
  ///
  /// A row 1.6.x wrote points at whichever message created it. The ordinary morning
  /// order is the issuer's confirmation at 08:00 and the bank's debit in the
  /// afternoon, so the row's own message often prints no balance and names no
  /// account, while the ₹44,000 sits on a different message in the same database.
  /// Reading only the row's own message is how the upgrade kept exactly the defect it
  /// was written to repair.
  ///
  /// A sighting is a transaction row whose message *is* a card payment at this
  /// amount. That is decided by parsing the message, not by trusting `kind` — a row
  /// written before the payment path set `kind` carries `'spend'`, and "the only
  /// transaction its message produced" is not enough to tell a payment from an
  /// ordinary ₹6,000 spend at the same shop.
  static Future<void> _backfillPaymentEvidence(sql.Database db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery('''
      SELECT p.id AS id, p.amount AS amount, p.paid_at AS paid_at,
             p.message_id AS message_id
        FROM card_payments p
       WHERE p.balance IS NULL OR p.cash_at IS NULL OR p.cash_message_id IS NULL
    ''');
    if (rows.isEmpty) return;

    final List<Map<String, Object?>> sightings = await db.rawQuery('''
      SELECT t.id AS id, t.message_id AS message_id, t.amount AS amount,
             t.account AS account, t.balance AS balance,
             t.occurred_at AS occurred_at, t.cash_flow AS cash_flow,
             t.kind AS kind, m.body AS body
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       ORDER BY t.occurred_at ASC, t.id ASC
    ''');

    // Parse each message once, not once per candidate row.
    final Map<String, bool> isPaymentBody = <String, bool>{};
    bool sightingIsPayment(Map<String, Object?> t) {
      if (t['kind'] == 'card_payment') return true;
      final String? body = t['body'] as String?;
      if (body == null) return false;
      return isPaymentBody.putIfAbsent(
        body,
        () =>
            paymentOf(body, nowMs: (t['occurred_at'] as num?)?.toInt() ?? 0) !=
            null,
      );
    }

    // The first account-side sighting of a movement owns its cash, and only one row
    // may name any one message. Tracked across rows so two rows at one amount cannot
    // both claim the same debit.
    final Set<int> claimedMessages = <int>{};

    for (final Map<String, Object?> row in rows) {
      final int rowId = (row['id']! as num).toInt();
      final double amount = (row['amount']! as num).toDouble();
      final int paidAt = (row['paid_at']! as num).toInt();

      final List<Map<String, Object?>> matches = sightings
          .where((Map<String, Object?> t) {
            final double? value = (t['amount'] as num?)?.toDouble();
            return value != null && (value - amount).abs() < 0.005;
          })
          .where(sightingIsPayment)
          .toList();
      if (matches.isEmpty) {
        // A payment the owner added by hand has no message and no sighting anywhere.
        // Its own `paid_at` is the only time the app knows, and it must not be left
        // with a NULL `cash_at`: every reader windows on that column.
        await db.update(
          'card_payments',
          <String, Object?>{'cash_at': paidAt},
          where: 'id = ? AND cash_at IS NULL',
          whereArgs: <Object?>[rowId],
        );
        continue;
      }

      // The row's own message first, then the nearest sighting, and a sighting that
      // printed a balance ahead of one that did not.
      matches.sort((Map<String, Object?> a, Map<String, Object?> b) {
        final int aOwn = a['message_id'] == row['message_id'] ? 1 : 0;
        final int bOwn = b['message_id'] == row['message_id'] ? 1 : 0;
        if (aOwn != bOwn) return bOwn - aOwn;
        final int aHas = a['balance'] != null ? 1 : 0;
        final int bHas = b['balance'] != null ? 1 : 0;
        if (aHas != bHas) return bHas - aHas;
        final int aGap = (((a['occurred_at'] as num?)?.toInt() ?? 0) - paidAt)
            .abs();
        final int bGap = (((b['occurred_at'] as num?)?.toInt() ?? 0) - paidAt)
            .abs();
        return aGap.compareTo(bGap);
      });

      // The balance and the account it belongs to come from the best sighting that
      // printed one. The gate is *evidence*, not elapsed time: the row is being given
      // the movement's own sides, and its cash owner below is the account-side
      // sighting. A 24-hour cut here is what left a genuine 1.6.x row — a debit the
      // bank confirmed three days later, a weekend or a statement run — upgraded with
      // `balance = NULL`, and the next real ₹6,000 of that amount then folded into it:
      // ₹12,000 left two accounts and the screen said one ₹6,000 payment. The widest
      // gap this data contains is the width of a bill cycle, so what bounds it is the
      // row's own statements, not a stopwatch.
      Map<String, Object?>? withBalance;
      for (final Map<String, Object?> t in matches) {
        if (t['balance'] == null) continue;
        if ((t['cash_flow'] as num?) != 1) continue;
        withBalance = t;
        break;
      }

      // The cash instant is when the money left an account, so it comes from a
      // sighting that moved cash — never from a card-side echo, whose `cash_flow` is 0
      // because no account moved. A row with no such sighting keeps `paid_at`: that is
      // the only time the app knows.
      Map<String, Object?>? accountSided;
      for (final Map<String, Object?> t in matches) {
        if ((t['cash_flow'] as num?) != 1) continue;
        final int messageId = (t['message_id']! as num).toInt();
        if (claimedMessages.contains(messageId)) continue;
        accountSided = t;
        break;
      }

      final Map<String, Object?> values = <String, Object?>{};
      if (withBalance != null) {
        values['balance'] = withBalance['balance'];
        if (withBalance['account'] != null) {
          values['balance_account'] = withBalance['account'];
        }
      }
      values['cash_at'] = accountSided != null
          ? (accountSided['occurred_at'] as num).toInt()
          : paidAt;
      // Where nothing on the account side saw this movement, no message may claim its
      // money: the column stays NULL, which reads as "no message owns this".
      values['cash_message_id'] = accountSided != null
          ? (accountSided['message_id']! as num).toInt()
          : null;
      if (accountSided != null) {
        claimedMessages.add((accountSided['message_id']! as num).toInt());
      }
      await db.update(
        'card_payments',
        values,
        where: 'id = ?',
        whereArgs: <Object?>[rowId],
      );
    }
  }

  // ---------------------------------------------------------------------------
  // version 13: a numberless card row keeps only what it can prove
  // ---------------------------------------------------------------------------

  /// Version 13: resolve a numberless card row, or leave it honestly empty.
  ///
  /// `ensureCard` used to mint a card for every numberless alert once an issuer
  /// had two cards, and `upsertCardBill` let a numberless restatement overwrite a
  /// named card's bill in the same cycle. On the owner's backup that left one
  /// `icici|null` row holding ₹97,818.62 of payments against ₹32,975.40 of debt —
  /// printed as −₹64,843.22, "the bank owes me" — while 5005 showed ₹18,218.62
  /// unpaid that had in fact been paid in full.
  ///
  /// The evidence is read in this order, and only the first that settles it is
  /// used:
  ///
  ///  1. **a tail named in the row's own messages** — "credit card 5005",
  ///     "XX2000", "RBL Bank Credit Card XX28". That message is evidence about
  ///     which card it is, so every row it produced belongs to that card.
  ///  2. **the issuer's only card** — a numberless row for an issuer with one
  ///     card can only be that card.
  ///  3. otherwise **nothing**. A payment whose amount matches another card's
  ///     bill is NOT used: in this very backup the ₹95,818.62 payment (5005's) and
  ///     the ₹95,818.62 bill (announced for 5005) sat on a row that was *also*
  ///     holding a ₹95,818.62 payment that is not 2000's, and the amounts collide
  ///     across the two real cards in both directions. A matched amount would have
  ///     moved one card's money onto the other, which is the failure this repair
  ///     exists to prevent. The unattributed row is left holding only what no
  ///     tailed card already holds, and `cardCycles` refuses to print it as debt.
  ///
  /// Idempotent: a second run finds the row resolved (deleted) or unchanged, and
  /// a row it leaves alone is left for the same reason twice.
  static Future<void> _applyV13(sql.Database db) async {
    await db.transaction<void>((sql.Transaction txn) async {
      // First, the "payments" that were only reminders.
      //
      // `paymentOf` used to read a bill reminder as a repayment of its own bill,
      // so the backup itself carries rows nobody paid: the owner's ₹95,818.62,
      // ₹21,699.69, ₹9,503.89, ₹4,559.25, ₹8,010.48 and ₹3,885.05 reminders,
      // ₹1,43,476.98 in total. They are on the card rows, both named and
      // numberless, so leaving them makes 5005's real ₹95,818.62 bill look settled
      // by a message that only asked for it. The row's own message decides: if the
      // text is a request, the repayment is not one.
      final List<Map<String, Object?>> payments = await txn.rawQuery('''
        SELECT p.id AS id, p.amount AS amount, p.message_id AS message_id,
               m.body AS body
          FROM card_payments p
          LEFT JOIN messages m ON m.id = p.message_id
      ''');
      for (final Map<String, Object?> p in payments) {
        final String? body = p['body'] as String?;
        // No message means no evidence that this is a repayment. A row written by
        // hand is not this repair's business (it is the owner's own entry), so it
        // is left alone — only rows whose message *is* present get judged.
        if (body == null) continue;
        final int at = DateTime.now().millisecondsSinceEpoch;
        // `paymentOf` is the one rule that decides what a repayment announcement
        // is. If it no longer reads this message as one, the row was written by a
        // build that read it wrong.
        if (paymentOf(body, nowMs: at) != null) continue;
        await txn.delete(
          'card_payments',
          where: 'id = ?',
          whereArgs: <Object?>[(p['id']! as num).toInt()],
        );
      }

      // D4: a stored card's issuer must agree with what today's `cardOf` says about
      // the message that created it.
      //
      // msg 688 ("Bill of INR 6940.16 for IDFC FIRST Bank Credit Card ... use the
      // Kotak Bank App") was filed under `kotak|7683` by the old `cardOf`, and its
      // ₹6,940.16 is the same November statement msg 693 states for `idfc|0798` —
      // so the backup showed a Kotak credit card the owner does not have, holding
      // another bank's debt. The D2 fix corrected `cardOf` for new messages, but a
      // stored row with a number is skipped by every repair below (they only ever
      // look at `last4 IS NULL`), and a restore never re-runs the parse. The check
      // is therefore per row, against its own message — never "delete the Kotak
      // row", because a genuine Kotak credit card in a future corpus is legitimate.
      await _reconcileRowIssuers(txn);

      // And the money rows themselves: `kind` and `cash_flow` are derived from the
      // body at ingest and read by every Money total, so a row written by a weaker
      // rule keeps its wrong side of the ledger until the next re-ingest. Placed
      // after the payment purge above so a row this repair just deleted cannot be
      // written back.
      await _reconcileTransactionRules(txn);

      final List<Map<String, Object?>> numberless = await txn.query(
        'cards',
        columns: <String>['id', 'issuer'],
        where: "last4 IS NULL OR last4 = ''",
        orderBy: 'id ASC',
      );
      for (final Map<String, Object?> row in numberless) {
        final int id = (row['id']! as num).toInt();
        final String issuer = row['issuer']! as String;
        final _CardEvidence evidence = await _evidenceFor(txn, id, issuer);
        if (evidence.tails.length == 1) {
          // One tail across every message this row produced: it is that card.
          final String tail = evidence.tails.single;
          final int? existing = await _cardIdFor(txn, issuer, tail);
          if (existing != null && existing != id) {
            await _foldInto(
              txn,
              source: <String, Object?>{
                'id': id,
                'issuer': issuer,
                'last4': null,
              },
              targetId: existing,
              evidence: evidence,
            );
            continue;
          }
          // One tail across the row's messages, and no card row for it yet: name
          // this row for it rather than inventing a second one beside it. In the
          // owner's backup the fold above always resolves it first, so this branch
          // is the defensive one — kept because a backup with no named row for that
          // tail would otherwise lose the bills it folds.
          await txn.update(
            'cards',
            <String, Object?>{'last4': tail},
            where: 'id = ?',
            whereArgs: <Object?>[id],
          );
          continue;
        }
        if (evidence.tails.length > 1) {
          continue; // the messages disagree; no guess
        }

        // No tail anywhere. One tailed card at this issuer is where it belongs.
        final List<Map<String, Object?>> tailed = await txn.query(
          'cards',
          columns: <String>['id'],
          where: "issuer = ? AND COALESCE(last4, '') <> ''",
          whereArgs: <Object?>[issuer],
          orderBy: 'id ASC',
        );
        if (tailed.length == 1) {
          await _foldInto(
            txn,
            source: <String, Object?>{
              'id': id,
              'issuer': issuer,
              'last4': null,
            },
            targetId: (tailed.single['id']! as num).toInt(),
            evidence: evidence,
          );
          continue;
        }

        // Several cards and no evidence. Keep only what no tailed card already
        // holds; a payment one of them has already recorded is not this row's.
        await _dropDuplicatedRows(txn, id);
      }

      // A numberless row's bill that a named card already states is the same
      // statement seen twice. Drop the echo before the residue sweep so a row left
      // holding nothing but echoes disappears with it.
      await _dropEchoBills(txn);

      // A numberless row that still holds nothing at all is residue.
      await txn.rawDelete('''
        DELETE FROM cards
         WHERE (last4 IS NULL OR last4 = '')
           AND id NOT IN (SELECT card_id FROM card_bills)
           AND id NOT IN (SELECT card_id FROM card_payments)
      ''');
    });
  }

  /// Make every stored money row agree with today's rules about its own message.
  ///
  /// The same invariant as [_reconcileRowIssuers], one table over: a stored row must
  /// say what the shipped rule says about the text that produced it. `cash_flow` is
  /// *derived* at ingest and then read by every Money total, so a rule that improves
  /// — as [isCashFlow] did for debit cards — leaves every row written by the old one
  /// uncounted forever. Measured on the owner's backup before this existed: 39
  /// spend rows worth ₹53,322.89 were stored `cash_flow = 0` while today's rule says
  /// the money left the bank, so the hero hid real spending until the next upgrade
  /// re-ingested everything. Restore and a fresh ingest disagreed about Money in
  /// exactly the way they disagreed about the tiles (D7).
  ///
  /// Narrow on purpose:
  ///
  ///  * only rows that have a live message to judge — a row written by hand is the
  ///    owner's own entry, not this repair's business;
  ///  * a message today's parser no longer reads as money at all loses its row. The
  ///    backup carries rows a weaker parser extracted from advertising ("Shop for
  ///    just Rs.4,263", "payment request of INR 5223 … Pay now") and one
  ///    ₹1,997,000,000 row from a body no bank sent. A fresh ingest writes none of
  ///    them, so a restore disagreed with it about Money by ₹1.99 crore — and the
  ///    figure on screen was the one nobody could act on.
  ///  * `kind` is repaired alongside the flag, because the two are one decision
  ///    (`kindOf` and `isCashFlow` are both functions of the same body) and fixing
  ///    half of it is how a debit spend came to be `card_payment` with cash zero.
  static Future<void> _reconcileTransactionRules(
    sql.DatabaseExecutor db,
  ) async {
    final Map<String, String> learnedCategories = <String, String>{
      for (final Map<String, Object?> r in await db.query(
        'merchant_rules',
        columns: <String>['merchant_key', 'category'],
      ))
        if ((r['merchant_key'] as String?)?.isNotEmpty == true)
          r['merchant_key']! as String: '${r['category'] ?? ''}',
    };
    String spendCategoryFor(String fallback, String? merchant) {
      if (merchant == null || merchant.trim().isEmpty) return fallback;
      final String? learned = learnedCategories[merchantKeyOf(merchant)];
      return learned == null || learned.isEmpty ? fallback : learned;
    }

    final List<Map<String, Object?>> rows = await db.rawQuery('''
      SELECT t.id AS id, t.direction AS direction, t.kind AS kind,
             t.instrument AS instrument, t.amount AS amount,
             t.currency AS currency, t.method AS method, t.account AS account,
             t.merchant AS merchant, t.category AS category,
             t.balance AS balance, t.available_limit AS available_limit,
             t.due_amount AS due_amount, t.occurred_at AS occurred_at,
             t.raw AS raw, t.cash_flow AS cash_flow,
             m.body AS body, m.received_at AS received_at,
             m.sender AS sender, m.category AS msg_category
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE COALESCE(t.manual, 0) = 0
    ''');
    for (final Map<String, Object?> row in rows) {
      final String? body = row['body'] as String?;
      if (body == null) continue;
      final int id = (row['id']! as num).toInt();
      final int at = (row['received_at'] as num?)?.toInt() ?? 0;
      final dynamic category = row['msg_category'] ?? 'personal';
      // Money is skipped entirely for spam, exactly as `extract()` does; the
      // transaction parser itself still applies the sender gate. Calling it
      // directly avoids re-reading codes, deliveries and reminders for every row
      // just to reconcile the ledger.
      final Transaction? today = '$category' == 'spam'
          ? null
          : extractTransaction(
              body,
              nowMs: at,
              sender: row['sender'] as String?,
            );
      if (today == null) {
        // Not a money movement by today's rules, so the row is not one.
        await db.delete(
          'transactions',
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
        continue;
      }
      // Every field that is a pure function of the message is re-derived, so a
      // restore of an old backup and an upgrade in place end with the same
      // amounts, directions, kinds and categories as a fresh ingest. The bank,
      // manual mark and excluded mark are not text derivations here and stay.
      final Map<String, Object?> next = <String, Object?>{
        'direction': today.direction,
        'kind': today.kind,
        'instrument': today.instrument,
        'amount': today.amount,
        'currency': today.currency,
        'method': today.method,
        'account': today.account,
        'merchant': today.merchant,
        'category': spendCategoryFor(today.category, today.merchant),
        'balance': today.balance,
        'available_limit': today.availableLimit,
        'due_amount': today.dueAmount,
        'occurred_at': today.occurredAt,
        'raw': today.raw,
        'cash_flow': today.cashFlow ? 1 : 0,
      };
      bool same(Object? a, Object? b) {
        if (a is num && b is num) return (a.toDouble() - b.toDouble()).abs() < 0.0001;
        return a == b;
      }
      final Map<String, Object?> changed = <String, Object?>{
        for (final MapEntry<String, Object?> e in next.entries)
          if (!same(row[e.key], e.value)) e.key: e.value,
      };
      if (changed.isEmpty) continue;
      await db.update(
        'transactions',
        changed,
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    }

    // A row the old parser dropped entirely is written now. The corpus has one:
    // an Equitas credit of ₹6,000 whose closing balance was also ₹6,000, which
    // the old "amount must not equal the balance" guard misread as unparseable.
    // A fresh ingest writes it, so a restore must too; a message whose money
    // the owner entered by hand is skipped. The verb pre-check keeps this from
    // re-parsing every OTP and delivery notice in a large inbox.
    final RegExp verbHint = RegExp(
      r'\b(?:debited|debit|spent|withdrawn|withdrawal|paid|payment\s+of|purchases?|purchased|'
      r'transferred|transfer\s+of|sent|deducted|charged|used\s+for|dr|credited|credit|'
      r'received|deposited|refund(?:ed)?|reversed|cashback|salary|added\s+to|cr)\b',
      caseSensitive: false,
    );
    final List<Map<String, Object?>> missing = await db.rawQuery('''
      SELECT m.id AS id, m.body AS body, m.received_at AS received_at,
             m.sender AS sender, m.category AS category
        FROM messages m
       WHERE COALESCE(m.deleted, 0) = 0
         AND COALESCE(m.blocked, 0) = 0
         AND m.category <> 'spam'
         AND NOT EXISTS (
           SELECT 1 FROM transactions t WHERE t.message_id = m.id
         )
    ''');
    for (final Map<String, Object?> row in missing) {
      final String? body = row['body'] as String?;
      if (body == null || !verbHint.hasMatch(body)) continue;
      final int at = (row['received_at'] as num?)?.toInt() ?? 0;
      final dynamic category = row['category'] ?? 'personal';
      final String? sender = row['sender'] as String?;
      final Transaction? today = '$category' == 'spam'
          ? null
          : extractTransaction(body, nowMs: at, sender: sender);
      if (today == null) continue;
      await db.insert('transactions', <String, Object?>{
        'message_id': (row['id']! as num).toInt(),
        'direction': today.direction,
        'kind': today.kind,
        'instrument': today.instrument,
        'method': today.method,
        'amount': today.amount,
        'currency': today.currency,
        'account': today.account,
        'bank': today.instrument == 'credit_card'
            ? null
            : (bankForSender(sender ?? '') ?? bankFromBody(body)),
        'merchant': today.merchant,
        'category': spendCategoryFor(today.category, today.merchant),
        'balance': today.balance,
        'available_limit': today.availableLimit,
        'due_amount': today.dueAmount,
        'occurred_at': today.occurredAt,
        'raw': today.raw,
        'cash_flow': today.cashFlow ? 1 : 0,
        'manual': 0,
        'excluded': 0,
      });
    }
  }

  /// Move, fold or drop every stored card row whose issuer disagrees with its own
  /// message.
  ///
  /// The invariant: **a row's issuer must be the issuer today's `cardOf` reads from
  /// the message that wrote the row.** `_applyV13` below only repairs rows with no
  /// number (`last4 IS NULL OR last4 = ''`), so a row mis-filed by an older
  /// `cardOf` — which had a fixed issuer preference order and let a relayer's name
  /// win — keeps its number and is skipped forever. The owner's backup is exactly
  /// that case: msg 688 states an IDFC bill and was stored under `kotak|7683`.
  ///
  /// Per row, never per issuer, and never by deletion: a future corpus may hold a
  /// genuine Kotak credit card, and that row is legitimate. What decides is the
  /// text of the row's own message.
  ///
  /// Where the issuer differs:
  ///
  ///  * the message names **no card number** — the row belongs to the issuer's row.
  ///    If that issuer has exactly one tailed card, fold into it; if it has none,
  ///    rename this row's issuer and keep what it holds; if it has several, the
  ///    message cannot pick one, so the row keeps its residue and the screen states
  ///    it rather than guessing (`cardCycles` will not draw a numberless row, and
  ///    `unattributedPayments` counts its money in words).
  ///  * the message **names a number** — reconcile on that number, which is the
  ///    same `(issuer, last4)` identity `ensureCard` uses.
  ///
  /// A bill moved onto a card that already states the same figure in the same cycle
  /// is the same statement seen twice, so it is dropped instead of added — that is
  /// what makes msg 688's ₹6,940.16 disappear into `idfc|0798`'s own row rather than
  /// doubling it.
  ///
  /// Idempotent: each step either makes the row agree (and the next run finds
  /// nothing) or leaves it alone for the same reason twice.
  static Future<void> _reconcileRowIssuers(sql.DatabaseExecutor db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery('''
      SELECT 'bill' AS kind, b.id AS row_id, b.card_id AS card_id, b.cycle_key AS cycle,
             b.due_amount AS amount, b.message_id AS message_id,
             c.issuer AS issuer, c.last4 AS last4, m.body AS body
        FROM card_bills b JOIN cards c ON c.id = b.card_id
        JOIN messages m ON m.id = b.message_id
      UNION ALL
      SELECT 'pay', p.id, p.card_id, p.cycle_key, p.amount, p.message_id,
             c.issuer, c.last4, m.body
        FROM card_payments p JOIN cards c ON c.id = p.card_id
        JOIN messages m ON m.id = p.message_id
      ORDER BY card_id, cycle
    ''');

    for (final Map<String, Object?> row in rows) {
      final String? body = row['body'] as String?;
      if (body == null) continue;
      final CardId? seen = cardOf(body);
      // A message that names no card at all is not evidence against the row: it
      // may be a form the parser has never seen, and moving money on the absence
      // of a reading is how four real cards became fourteen.
      if (seen == null || seen.issuer == row['issuer']) continue;

      final int sourceId = (row['card_id']! as num).toInt();
      final int? targetId = await _issuerTargetFor(db, sourceId, seen);
      if (targetId == null) continue;

      if (row['kind'] == 'bill') {
        await _moveOneBill(
          db,
          billId: (row['row_id']! as num).toInt(),
          cycle: row['cycle']! as String,
          to: targetId,
        );
      } else {
        await _moveOnePayment(
          db,
          paymentId: (row['row_id']! as num).toInt(),
          amount: (row['amount']! as num).toDouble(),
          messageId: (row['message_id'] as num?)?.toInt(),
          to: targetId,
        );
      }
    }

    // A row that only ever held the mis-filed debt is residue now. Same rule as the
    // sweep at the end of `_applyV13`: a card with neither a bill nor a payment is
    // not a card the owner holds.
    await _deleteEmptyCards(db);
  }

  /// Which card row [seen] says a message filed on [sourceId] belongs to, or null
  /// when the message cannot pick one.
  static Future<int?> _issuerTargetFor(
    sql.DatabaseExecutor db,
    int sourceId,
    CardId seen,
  ) async {
    final String issuer = seen.issuer;
    final String? tail = seen.last4;

    if (tail != null && tail.isNotEmpty) {
      // The message names a number: `(issuer, last4)` is the card, exactly as
      // `ensureCard` decides it. Mint it when it does not exist yet — the row being
      // repaired was minted from a wrong reading, so its own tail is not evidence
      // that the card in this message has never been seen.
      final int? existing = await _cardIdFor(db, issuer, tail);
      if (existing != null) {
        return existing == sourceId ? null : existing;
      }
      return _insertCard(db, issuer: issuer, last4: tail, label: seen.label);
    }

    // No number in the message. The issuer's only tailed card is the one card it
    // can be; several make it unattributable.
    final List<Map<String, Object?>> tailed = await db.query(
      'cards',
      columns: <String>['id'],
      where: "issuer = ? AND COALESCE(last4, '') <> ''",
      whereArgs: <Object?>[issuer],
      orderBy: 'id ASC',
    );
    if (tailed.length == 1) {
      final int id = (tailed.single['id']! as num).toInt();
      return id == sourceId ? null : id;
    }

    // Several cards: leave the row where it is but give it the right issuer, so the
    // screen can state the money instead of hiding it on another bank's card. The
    // row keeps no number (`seen.last4` is null), so it is never drawn as a card
    // the owner holds.
    await db.update(
      'cards',
      <String, Object?>{'issuer': issuer, 'last4': null},
      where: 'id = ?',
      whereArgs: <Object?>[sourceId],
    );
    return null;
  }

  /// Re-point one bill, folding it into an existing (card, cycle) rather than
  /// drawing the same statement twice.
  static Future<void> _moveOneBill(
    sql.DatabaseExecutor db, {
    required int billId,
    required String cycle,
    required int to,
  }) async {
    final List<Map<String, Object?>> existing = await db.query(
      'card_bills',
      columns: <String>['id', 'due_amount', 'updated_at'],
      where: 'card_id = ? AND cycle_key = ?',
      whereArgs: <Object?>[to, cycle],
      limit: 1,
    );
    if (existing.isEmpty) {
      await db.update(
        'card_bills',
        <String, Object?>{'card_id': to},
        where: 'id = ?',
        whereArgs: <Object?>[billId],
      );
      return;
    }
    // The target already states this cycle. The moved row is either the same
    // statement (drop it — one debt, one row) or a newer correction of it.
    final List<Map<String, Object?>> mine = await db.query(
      'card_bills',
      columns: <String>['due_amount', 'updated_at'],
      where: 'id = ?',
      whereArgs: <Object?>[billId],
      limit: 1,
    );
    if (mine.isNotEmpty && _billWins(mine.first, existing.first)) {
      await db.delete(
        'card_bills',
        where: 'id = ?',
        whereArgs: <Object?>[existing.first['id']],
      );
      await db.update(
        'card_bills',
        <String, Object?>{'card_id': to},
        where: 'id = ?',
        whereArgs: <Object?>[billId],
      );
      return;
    }
    await db.delete(
      'card_bills',
      where: 'id = ?',
      whereArgs: <Object?>[billId],
    );
  }

  /// Re-point one repayment, folding an exact re-sighting into the target row.
  static Future<void> _moveOnePayment(
    sql.DatabaseExecutor db, {
    required int paymentId,
    required double amount,
    required int? messageId,
    required int to,
  }) async {
    final List<Map<String, Object?>> existing = await db.rawQuery(
      'SELECT id FROM card_payments '
      ' WHERE card_id = ? AND ABS(amount - ?) < 0.005 AND paid_at = ? AND id != ? '
      '   AND COALESCE(message_id, -1) = ? '
      ' LIMIT 1',
      <Object?>[
        to,
        amount,
        await _paidAtOf(db, paymentId),
        paymentId,
        messageId ?? -1,
      ],
    );
    if (existing.isNotEmpty) {
      await db.delete(
        'card_payments',
        where: 'id = ?',
        whereArgs: <Object?>[paymentId],
      );
      return;
    }
    await db.update(
      'card_payments',
      <String, Object?>{
        'card_id': to,
        // The card id is baked into the key, so the old one names a row that may
        // be about to disappear.
        'dedupe_key': paymentKeyOf(
          to,
          amount,
          await _paidAtOf(db, paymentId),
          messageId,
        ),
      },
      where: 'id = ?',
      whereArgs: <Object?>[paymentId],
    );
  }

  static Future<int> _paidAtOf(sql.DatabaseExecutor db, int paymentId) async {
    final List<Map<String, Object?>> rows = await db.query(
      'card_payments',
      columns: <String>['paid_at'],
      where: 'id = ?',
      whereArgs: <Object?>[paymentId],
      limit: 1,
    );
    return rows.isEmpty ? 0 : (rows.first['paid_at']! as num).toInt();
  }

  /// Keep only the payments on a numberless row that no named card counts.
  ///
  /// The comparison is amount, cycle and *message* — never the amount alone, which
  /// collides across two real cards of one issuer: the owner's ₹95,818.62 appears
  /// as 5005's bill and as a numberless echo of it, in both directions. And never
  /// the instant alone either: two genuine payments of the same amount can share a
  /// second, and the first version of this rule moved a real ₹2,000 repayment off
  /// the numberless row and left 2000 with ₹97,818.62 against ₹32,975.40.
  ///
  /// A *bill* is not touched here. The steps above have already resolved a
  /// numberless row whose messages name a tail, and a numberless bill with no twin
  /// is left where it is — V7's rule, pinned in `card_merge_test.dart`. Deleting
  /// that bill outright was tried, measured against the owner's backup, and found
  /// to change nothing (the row is resolved a step earlier), so it is not kept.
  ///
  /// Order-independent on purpose: `upsertCardBill` refuses to write an echo beside
  /// a named bill, and this drops one that arrived first. A fresh database and a
  /// restored backup must agree.
  static Future<void> _dropDuplicatedRows(
    sql.DatabaseExecutor db,
    int cardId,
  ) async {
    await db.rawDelete(
      '''
      DELETE FROM card_payments
       WHERE card_id = ?
         AND EXISTS (
               SELECT 1 FROM card_payments p
                 JOIN cards c ON c.id = p.card_id
                WHERE c.issuer = (SELECT issuer FROM cards WHERE id = ?)
                  AND COALESCE(c.last4, '') <> ''
                  AND ABS(p.amount - card_payments.amount) < 0.005
                  AND p.paid_at = card_payments.paid_at
                  AND COALESCE(p.message_id, -1) = COALESCE(card_payments.message_id, -1)
                  AND p.card_id <> card_payments.card_id
             )
    ''',
      <Object?>[cardId, cardId],
    );
  }

  /// Drop the bills on a numberless row that a named card already states.
  ///
  /// The same statement arrives twice: the relayer's alert says "Bill of INR
  /// 32,975.40 for ICICI Credit card has been generated", the issuer's says "bill
  /// ready for credit card 2000". Two CardIds, two rows, one debt — and on the
  /// Cards screen the owner reads ₹32,975.40 twice. Five statements in the backup
  /// do this (slice|2026-12 9,503.89; icici|2026-09 51,527.95, 2026-10 3,885.05,
  /// 2026-11 32,975.40 and 95,818.62), ₹42,479.29 of debt counted twice on screen.
  ///
  /// The twin must match on issuer, cycle and amount, and the row being dropped
  /// must be one we cannot name. A *named* card's bill is never touched: two real
  /// cards of one issuer can legitimately carry the same figure in the same cycle
  /// (the owner's 2000 and 5005 both do), and only the numberless copy is provably
  /// the echo. `upsertCardBill` refuses to write such an echo; this removes the ones
  /// a 1.8.0 database and the owner's backup already carry.
  static Future<void> _dropEchoBills(sql.DatabaseExecutor db) async {
    await db.rawDelete('''
      DELETE FROM card_bills
       WHERE card_bills.card_id IN (
               SELECT id FROM cards WHERE COALESCE(last4, '') = ''
             )
         AND EXISTS (
               SELECT 1 FROM card_bills b
                 JOIN cards c ON c.id = b.card_id
                WHERE c.issuer = (SELECT issuer FROM cards WHERE id = card_bills.card_id)
                  AND COALESCE(c.last4, '') <> ''
                  AND b.cycle_key = card_bills.cycle_key
                  AND ABS(b.due_amount - card_bills.due_amount) < 0.005
             )
    ''');
  }

  /// Version 12: one conversation per real sender, and a bank beside an account.
  ///
  /// Two owner-reported defects share one root cause: the app keyed things on
  /// the raw sender *header* instead of on the sender. A real header is
  /// `XX-BRAND-C` — a per-carrier route, the brand, and the operator's category
  /// letter — so the owner's 3,265 messages produced **678 threads for 378 real
  /// senders**, with SLCBNK alone split 23 ways (`AD-SLCBNK-S`, `VM-SLCBNK-T`,
  /// `AX-SLCBNK-S`, …). "Grouping from the same sender is not working properly"
  /// is exactly that, and a fix that only affects new messages would leave 3,265
  /// rows of history orphaned — so this migration rewrites the existing threads
  /// rather than letting the next ingest do the work.
  ///
  /// The same reasoning gives the second half: an account row stored `XX1547`
  /// with no bank, because nothing ever wrote one down. The bank is derivable
  /// from the brand of the message that carried the debit, and this fills it in
  /// for the rows already in the database.
  ///
  /// Both halves are idempotent. The thread merge only ever deletes rows it has
  /// moved every message off, and the bank backfill only writes where the column
  /// is still empty, so a second run (or a restore that replays the migration)
  /// finds nothing to change.
  static Future<void> _applyV12(sql.Database db) async {
    // ---- threads: a stable key per real sender ---------------------------
    final List<Map<String, Object?>> threadCols = await db.rawQuery(
      'PRAGMA table_info(threads)',
    );
    bool hasThreadCol(String name) =>
        threadCols.any((Map<String, Object?> c) => c['name'] == name);
    if (!hasThreadCol('thread_key')) {
      await db.execute('ALTER TABLE threads ADD COLUMN thread_key TEXT');
    }
    // Messages carry their own key so a conversation query is an indexed
    // equality on the message table rather than a join per row.
    final List<Map<String, Object?>> msgCols = await db.rawQuery(
      'PRAGMA table_info(messages)',
    );
    bool hasMsgCol(String name) =>
        msgCols.any((Map<String, Object?> c) => c['name'] == name);
    if (!hasMsgCol('thread_key')) {
      await db.execute('ALTER TABLE messages ADD COLUMN thread_key TEXT');
    }

    await db.transaction<void>((sql.Transaction txn) async {
      // Every message gets its key first, then the threads are folded.
      final List<Map<String, Object?>> messages = await txn.query(
        'messages',
        columns: <String>['id', 'sender'],
      );
      for (final Map<String, Object?> m in messages) {
        final int id = (m['id']! as num).toInt();
        await txn.update(
          'messages',
          <String, Object?>{'thread_key': senderKey('${m['sender'] ?? ''}')},
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
      }

      // Group the existing threads by their new key, keeping the oldest row as
      // the survivor.
      final List<Map<String, Object?>> threads = await txn.query(
        'threads',
        columns: <String>[
          'id',
          'address',
          'name',
          'last_at',
          'category',
          'muted',
          'archived',
          'created_at',
          'blocked',
        ],
        orderBy: 'id ASC',
      );
      final Map<String, int> survivor = <String, int>{};
      final Map<String, Map<String, Object?>> survivorRow =
          <String, Map<String, Object?>>{};
      final Map<int, String> keyOfThread = <int, String>{};
      for (final Map<String, Object?> t in threads) {
        final int id = (t['id']! as num).toInt();
        final String key = senderKey('${t['address'] ?? ''}');
        keyOfThread[id] = key;
        await txn.update(
          'threads',
          <String, Object?>{'thread_key': key},
          where: 'id = ?',
          whereArgs: <Object?>[id],
        );
        if (!survivor.containsKey(key)) {
          survivor[key] = id;
          survivorRow[key] = t;
          continue;
        }
        final int into = survivor[key]!;
        // Move every message off the duplicate before deleting it, so no row is
        // ever orphaned pointing at a thread that no longer exists.
        await txn.update(
          'messages',
          <String, Object?>{'thread_id': into},
          where: 'thread_id = ?',
          whereArgs: <Object?>[id],
        );
        // The merged thread keeps the union of the flags: if any one of the
        // variants was muted, blocked or archived, the whole conversation is.
        // Losing a block would let a blocked sender's mail reappear; losing a
        // mute would start waking the owner again.
        final Map<String, Object?> keep = survivorRow[key]!;
        final Map<String, Object?> values = <String, Object?>{
          'muted':
              (((keep['muted'] as num?)?.toInt() ?? 0) == 1 ||
                  ((t['muted'] as num?)?.toInt() ?? 0) == 1)
              ? 1
              : 0,
          'archived':
              (((keep['archived'] as num?)?.toInt() ?? 0) == 1 ||
                  ((t['archived'] as num?)?.toInt() ?? 0) == 1)
              ? 1
              : 0,
          'blocked':
              (((keep['blocked'] as num?)?.toInt() ?? 0) == 1 ||
                  ((t['blocked'] as num?)?.toInt() ?? 0) == 1)
              ? 1
              : 0,
        };
        final int lastA = ((keep['last_at'] as num?)?.toInt() ?? 0);
        final int lastB = ((t['last_at'] as num?)?.toInt() ?? 0);
        if (lastB > lastA) {
          values['last_at'] = lastB;
          values['category'] = t['category'];
        }
        if ((values['blocked'] as int?) == 1) values['category'] = 'spam';
        await txn.update(
          'threads',
          values,
          where: 'id = ?',
          whereArgs: <Object?>[into],
        );
        survivorRow[key] = <String, Object?>{...keep, ...values};
        await txn.delete('threads', where: 'id = ?', whereArgs: <Object?>[id]);
        // Any message rows that named the deleted thread by id are already moved,
        // but the key map below needs the survivor for both.
        keyOfThread[id] = key;
      }

      // Re-point anything still holding a duplicate's id (a row inserted between
      // the two statements above, or a child table's foreign id).
      for (final MapEntry<String, int> e in survivor.entries) {
        await txn.update(
          'messages',
          <String, Object?>{'thread_id': e.value, 'thread_key': e.key},
          where: 'thread_key = ?',
          whereArgs: <Object?>[e.key],
        );
      }

      await txn.execute(
        'CREATE INDEX IF NOT EXISTS idx_threads_key ON threads(thread_key)',
      );
      await txn.execute(
        'CREATE INDEX IF NOT EXISTS idx_messages_thread_key ON messages(thread_key)',
      );
    });

    // ---- accounts: the bank beside the tail ------------------------------
    final List<Map<String, Object?>> txnCols = await db.rawQuery(
      'PRAGMA table_info(transactions)',
    );
    bool hasTxnCol(String name) =>
        txnCols.any((Map<String, Object?> c) => c['name'] == name);
    if (!hasTxnCol('bank')) {
      await db.execute('ALTER TABLE transactions ADD COLUMN bank TEXT');
    }

    await db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.rawQuery('''
        SELECT t.id AS id, t.account AS account, t.instrument AS instrument,
               m.sender AS sender
          FROM transactions t
          JOIN messages m ON m.id = t.message_id
         WHERE COALESCE(t.account, '') <> ''
           AND COALESCE(t.bank, '') = ''
      ''');
      for (final Map<String, Object?> row in rows) {
        final String? bank = bankForSender('${row['sender'] ?? ''}');
        if (bank == null) continue;
        await txn.update(
          'transactions',
          <String, Object?>{'bank': bank},
          where: 'id = ?',
          whereArgs: <Object?>[(row['id']! as num).toInt()],
        );
      }
    });
  }

  static Future<void> _migrate(sql.Database db, int from, int to) async {
    if (from < 2) await _applyV2(db);
    if (from < 3) await _applyV3(db);
    if (from < 4) await _applyV4(db);
    if (from < 5) await _applyV5(db);
    if (from < 6) await _applyV6(db);
    if (from < 7) await _applyV7(db);
    if (from < 8) await _applyV8(db);
    if (from < 9) await _applyV9(db);
    if (from < 10) await _applyV10(db);
    if (from < 11) await _applyV11(db);
    if (from < 12) {
      await _applyV12(db);
    }
    // Columns V13's repair reads must exist before it runs. The repair checks
    // `transactions.manual` so a person's correction survives an upgrade.
    if (from < 14) {
      await _applyV14(db);
    }
    // v22's reminder columns must exist before v15/v16 rebuild reminders through
    // the current extractor, which writes booking_status and pnr_checked_at.
    if (from < 22) {
      await _applyV22(db);
    }
    if (from < 13) {
      await _applyV13(db);
    }
    if (from < 15) {
      await _applyV15(db);
    }
    if (from < 16) {
      await _applyV16(db);
    }
    if (from < 17) {
      await _applyV17(db);
    }
    if (from < 18) {
      await _applyV18(db);
    }
    if (from < 19) {
      await _applyV19(db);
    }
    if (from < 20) {
      await _applyV20(db);
    }
    if (from < 21) {
      await _applyV21(db);
    }
  }

  /// Version 22: PNR status tracking on train reminders — original booking
  /// status and when the current status was last checked/updated.
  static Future<void> _applyV22(sql.Database db) async {
    final List<Map<String, Object?>> cols = await db.rawQuery('PRAGMA table_info(reminders)');
    final Set<String> have = <String>{for (final Map<String, Object?> c in cols) '${c['name']}'};
    if (!have.contains('booking_status')) {
      await db.execute('ALTER TABLE reminders ADD COLUMN booking_status TEXT');
    }
    if (!have.contains('pnr_checked_at')) {
      await db.execute('ALTER TABLE reminders ADD COLUMN pnr_checked_at INTEGER');
    }
  }

  /// Version 21: conversation pin/rename, richer parcel cards and scheduled SMS.
  ///
  /// `threads.pinned` and `display_name` make a conversation a first-class row
  /// rather than only a sender key; `deliveries` gains the details a courier SMS
  /// carries (item, COD, agent, tracking link, order id) and a dismiss flag;
  /// `scheduled_sms` holds messages the owner queued to send later. All additions
  /// are guarded so fresh install and upgrade converge on the same shape.
  static Future<void> _applyV21(sql.Database db) async {
    Future<bool> hasCol(String table, String col) async {
      final List<Map<String, Object?>> cols = await db.rawQuery('PRAGMA table_info($table)');
      return cols.any((Map<String, Object?> c) => c['name'] == col);
    }

    for (final String col in <String>['pinned', 'display_name']) {
      if (!await hasCol('threads', col)) {
        await db.execute(
          col == 'pinned'
              ? 'ALTER TABLE threads ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0'
              : 'ALTER TABLE threads ADD COLUMN display_name TEXT',
        );
      }
    }
    for (final (String name, String type) in <(String, String)>[
      ('item_name', 'TEXT'),
      ('cod_amount', 'REAL'),
      ('agent_phone', 'TEXT'),
      ('tracking_url', 'TEXT'),
      ('order_id', 'TEXT'),
      ('dismissed', 'INTEGER NOT NULL DEFAULT 0'),
    ]) {
      if (!await hasCol('deliveries', name)) {
        await db.execute('ALTER TABLE deliveries ADD COLUMN $name $type');
      }
    }
    for (final (String name, String type) in <(String, String)>[
      ('total_limit', 'REAL'),
      ('outstanding', 'REAL'),
      ('limits_at', 'INTEGER'),
    ]) {
      if (!await hasCol('cards', name)) {
        await db.execute('ALTER TABLE cards ADD COLUMN $name $type');
      }
    }
    await db.execute('''
      CREATE TABLE IF NOT EXISTS scheduled_sms (
        id              INTEGER PRIMARY KEY AUTOINCREMENT,
        to_address      TEXT NOT NULL,
        body            TEXT NOT NULL,
        send_at         INTEGER NOT NULL,
        subscription_id INTEGER,
        status          TEXT NOT NULL DEFAULT 'pending',
        created_at      INTEGER NOT NULL,
        sent_at         INTEGER,
        error           TEXT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_scheduled_sms_due '
      'ON scheduled_sms(status, send_at)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS investments (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        message_id  INTEGER NOT NULL,
        name        TEXT NOT NULL,
        kind        TEXT NOT NULL,
        action      TEXT NOT NULL,
        amount      REAL NOT NULL,
        units       REAL,
        nav         REAL,
        created_at  INTEGER NOT NULL,
        UNIQUE(message_id, name, amount)
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_investments_message '
      'ON investments(message_id)',
    );
  }

  /// Version 20: re-derive every stored travel reminder once more from its
  /// source SMS, now that the compact IRCTC format parses class/route/coach/seat.
  /// Schema shape is unchanged from v19; the bump is the one-time trigger.
  static Future<void> _applyV20(sql.Database db) async {
    await _backfillTravelDetails(db);
  }

  /// Version 19: the rest of what an IRCTC ticket SMS carries — boarding point,
  /// chart status, berth type, train name and ticket status — stored beside
  /// coach/seat so the trip card and banner can show them without re-reading
  /// the message. Existing travel reminders are re-derived once from their
  /// source SMS, so already-stored tickets gain the new details on upgrade.
  static Future<void> _applyV19(sql.Database db) async {
    final List<Map<String, Object?>> cols = await db.rawQuery('PRAGMA table_info(reminders)');
    final Set<String> have = <String>{for (final Map<String, Object?> c in cols) '${c['name']}'};
    Future<void> add(String name, String type) async {
      if (!have.contains(name)) {
        await db.execute('ALTER TABLE reminders ADD COLUMN $name $type');
      }
    }
    await add('boarding_point', 'TEXT');
    await add('chart_status', 'TEXT');
    await add('berth', 'TEXT');
    await add('train_name', 'TEXT');
    await add('ticket_status', 'TEXT');
    await _backfillTravelDetails(db);
  }

  /// Re-read the source SMS of every stored travel reminder and refresh the
  /// ticket details (labels, coach/seat, class, boarding point, chart status,
  /// berth, train name/number, ticket status). Idempotent.
  static Future<void> _backfillTravelDetails(sql.DatabaseExecutor db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery('''
      SELECT r.id AS id, m.body AS body, m.received_at AS received_at
        FROM reminders r JOIN messages m ON m.id = r.message_id
       WHERE r.kind = 'travel' AND r.message_id > 0
    ''');
    for (final Map<String, Object?> row in rows) {
      final int id = ((row['id'] as num?) ?? 0).toInt();
      final int received = ((row['received_at'] as num?) ?? 0).toInt();
      final Reminder? r = extractReminder('${row['body'] ?? ''}', nowMs: received);
      if (r == null || r.kind != 'travel') continue;
      final Map<String, Object?> values = <String, Object?>{
        'boarding_point': r.boardingPoint,
        'chart_status': r.chartStatus,
        'berth': r.berth,
        'train_name': r.trainName,
        'ticket_status': r.ticketStatus,
        if (r.coach != null) 'coach': r.coach,
        if (r.seat != null) 'seat': r.seat,
        if (r.travelClass != null) 'travel_class': r.travelClass,
        if (r.trainNo != null) 'vehicle_no': r.trainNo,
        if (r.fromStation != null) 'from_code': r.fromStation,
        if (r.toStation != null) 'to_code': r.toStation,
      };
      await db.update('reminders', values, where: 'id = ?', whereArgs: <Object?>[id]);
    }
  }

  /// Version 18: bookings/outings found in SMS (BookMyShow, RedBus, District,
  /// TicketNew, IRCTC UTS, other travel apps) that are not dated journeys.
  ///
  /// The table is *derived* from messages, like reminders: the backfill parses
  /// messages already stored so an upgrade surfaces the owner's old booking SMS
  /// without a re-import. A message that already produced a dated travel
  /// reminder (train/flight with a departure) stays in the timeline only.
  static Future<void> _applyV18(sql.Database db) async {
    await db.execute("""
      CREATE TABLE IF NOT EXISTS bookings (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        fingerprint TEXT NOT NULL UNIQUE,
        message_id  INTEGER NOT NULL,
        brand       TEXT NOT NULL,
        category    TEXT NOT NULL,
        ref         TEXT,
        detail      TEXT,
        from_place  TEXT,
        to_place    TEXT,
        url         TEXT,
        event_at    INTEGER,
        created_at  INTEGER
      )
    """);
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_bookings_message ON bookings(message_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_bookings_event ON bookings(event_at)',
    );
    await _backfillBookings(db);
  }

  /// Parse booking SMS already in the database into the bookings table. Safe to
  /// run repeatedly: the fingerprint is unique and new rows ignore conflicts, so
  /// the same booking texted by two senders folds into one card.
  static Future<void> _backfillBookings(sql.DatabaseExecutor db) async {
    final List<Map<String, Object?>> rows = await db.rawQuery("""
      SELECT id, sender, body, received_at FROM messages
       WHERE deleted = 0 AND direction != 'out'
         AND (
           UPPER(sender) LIKE '%BMSHOW%' OR UPPER(sender) LIKE '%DSTRKT%'
           OR UPPER(sender) LIKE '%REDBUS%' OR UPPER(sender) LIKE '%TKTNEW%'
           OR UPPER(sender) LIKE '%IRSMS%' OR UPPER(sender) LIKE '%IRCTCi%'
           OR UPPER(sender) LIKE '%MAKEMYTRIP%' OR UPPER(sender) LIKE '%GOIBIBO%'
           OR UPPER(sender) LIKE '%IXIGO%' OR UPPER(sender) LIKE '%CLEARTRIP%'
           OR UPPER(sender) LIKE '%EASEMYTRIP%' OR UPPER(sender) LIKE '%ABHIBUS%'
           OR UPPER(sender) LIKE '%YATRA%' OR UPPER(sender) LIKE '%CONFIRMTKT%'
           OR LOWER(body) LIKE '%bookmyshow%' OR LOWER(body) LIKE '%redbus%'
           OR LOWER(body) LIKE '%ticketnew%' OR LOWER(body) LIKE '%unreserved ticket%'
           OR LOWER(body) LIKE '%-district%'
         )
       ORDER BY received_at DESC
       LIMIT 3000
    """);
    for (final Map<String, Object?> row in rows) {
      final int messageId = ((row['id'] as num?) ?? 0).toInt();
      final int received = ((row['received_at'] as num?) ?? 0).toInt();
      final Booking? booking = extractBooking(
        sender: '${row['sender'] ?? ''}',
        body: '${row['body'] ?? ''}',
        nowMs: received,
      );
      if (booking == null) continue;
      final List<Map<String, Object?>> trip = await db.query(
        'reminders',
        columns: <String>['id'],
        where: "message_id = ? AND kind = 'travel'",
        whereArgs: <Object?>[messageId],
        limit: 1,
      );
      if (trip.isNotEmpty) continue;
      await _upsertBooking(db, messageId: messageId, booking: booking, now: received);
    }
  }

  static Future<void> _upsertBooking(
    sql.DatabaseExecutor db, {
    required int messageId,
    required Booking booking,
    required int now,
  }) async {
    await db.insert(
      'bookings',
      <String, Object?>{
        'fingerprint': booking.fingerprint,
        'message_id': messageId,
        'brand': booking.brand,
        'category': booking.category,
        'ref': booking.ref,
        'detail': booking.detail,
        'from_place': booking.from,
        'to_place': booking.to,
        'url': booking.url,
        'event_at': booking.eventAt,
        'created_at': now,
      },
      conflictAlgorithm: sql.ConflictAlgorithm.ignore,
    );
  }

  /// Version 17: an index that serves the inbox list in stored order.
  ///
  /// The first inbox page used `idx_messages_live_rank (deleted=?)` and then
  /// sorted every live row in a TEMP B-TREE before LIMIT could apply — a full
  /// scan and sort on a 3,000+ message mailbox. This index matches the WHERE
  /// (deleted, blocked) and the ORDER BY (received_at DESC, id DESC), so SQLite
  /// walks it and stops after the page.
  static Future<void> _applyV17(sql.Database db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_messages_live_order '
      'ON messages(deleted, blocked, received_at DESC, id DESC)',
    );
  }

  /// Version 16: re-derive stored money rows and pending reminders from the
  /// corpus-audit parser fixes.
  ///
  /// The 3,267-message audit found rows the previous parser wrote wrong: slice
  /// amounts truncated at a zero-width joiner after the comma (₹2,000 stored as
  /// ₹2), a BPCL ₹1,000 fuel purchase stored as the ₹108.12 per-litre rate,
  /// false debits from cooling-period and revoked-mandate notices, a card
  /// reversal stored as another card payment, and slice pocket moves counted as
  /// spending. All of these are derivations from the message text, so an
  /// upgraded phone must recompute them once rather than keep the old amounts
  /// until the next re-import. Pending auto reminders are rebuilt through the
  /// same extractor, which also fills the BSNL bill amount that arrives without
  /// a rupee sign. Manual transactions, settled reminders and user-corrected
  /// rows keep their owner's values.
  static Future<void> _applyV16(sql.Database db) async {
    await _reconcileTransactionRules(db);
    await _applyV15(db);
  }

  /// Version 14: the columns the owner-facing corrections and reminders need.
  ///
  /// Every addition is checked against `PRAGMA table_info` first, so running it
  /// on a fresh install (where [_create] calls it after v12) and on an upgrade
  /// that somehow already has a column both end in one shape instead of a
  /// duplicate-column error that bricks the upgrade.
  static Future<void> _applyV14(sql.Database db) async {
    Future<bool> hasCol(String table, String col) async {
      final List<Map<String, Object?>> cols = await db.rawQuery(
        'PRAGMA table_info($table)',
      );
      return cols.any((Map<String, Object?> c) => c['name'] == col);
    }

    if (!await hasCol('transactions', 'manual')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN manual INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!await hasCol('transactions', 'excluded')) {
      await db.execute(
        'ALTER TABLE transactions ADD COLUMN excluded INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!await hasCol('card_payments', 'movement_id')) {
      await db.execute('ALTER TABLE card_payments ADD COLUMN movement_id TEXT');
    }
    if (!await hasCol('card_payments', 'manual')) {
      await db.execute(
        'ALTER TABLE card_payments ADD COLUMN manual INTEGER NOT NULL DEFAULT 0',
      );
    }
    if (!await hasCol('reminders', 'lead_minutes')) {
      await db.execute(
        'ALTER TABLE reminders ADD COLUMN lead_minutes INTEGER NOT NULL DEFAULT 1440',
      );
    }
    if (!await hasCol('reminders', 'recurrence')) {
      await db.execute('ALTER TABLE reminders ADD COLUMN recurrence TEXT');
    }
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_card_payments_movement '
      'ON card_payments(movement_id)',
    );
    await db.execute('''
      CREATE TABLE IF NOT EXISTS merchant_rules (
        merchant_key TEXT PRIMARY KEY,
        category     TEXT NOT NULL,
        created_at   INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS account_labels (
        account_key TEXT PRIMARY KEY,
        label       TEXT NOT NULL,
        updated_at  INTEGER NOT NULL
      )
    ''');
    // Backfill bank names for rows whose sender brand was unknown but whose body
    // named the bank ("HDFC Bank", "ICICI Bank", ...). Idempotent: only empty
    // banks are touched.
    final List<Map<String, Object?>> needBank = await db.rawQuery('''
      SELECT t.id AS id, t.account AS account, t.instrument AS instrument,
             m.sender AS sender, m.body AS body
        FROM transactions t JOIN messages m ON m.id = t.message_id
       WHERE COALESCE(t.bank, '') = ''
         AND COALESCE(t.account, '') <> ''
         AND COALESCE(t.instrument, '') <> 'credit_card'
    ''');
    for (final Map<String, Object?> row in needBank) {
      final String? bank = bankForSender('${row['sender'] ?? ''}') ??
          bankFromBody('${row['body'] ?? ''}');
      if (bank == null) continue;
      await db.update(
        'transactions',
        <String, Object?>{'bank': bank},
        where: 'id = ?',
        whereArgs: <Object?>[(row['id']! as num).toInt()],
      );
    }
  }

  /// Version 15: travel ticket detail on a reminder, and a clean pending list.
  ///
  /// The first imports produced travel reminders titled just "Travel" for
  /// IRCTC chart messages (no seat, no train) and folded unrelated journeys
  /// together within three days; bill issuers were parsed as "Pay ICICI" or
  /// "FIRST Bank" so one ICICI statement became three. The pending auto
  /// reminders are re-derived through today's extractor once on upgrade;
  /// settled history and manual reminders are left alone.
  static Future<void> _applyV15(sql.Database db) async {
    Future<bool> hasCol(String table, String col) async {
      final List<Map<String, Object?>> cols = await db.rawQuery('PRAGMA table_info($table)');
      return cols.any((Map<String, Object?> c) => c['name'] == col);
    }

    for (final String col in <String>[
      'ref_no',
      'vehicle_no',
      'travel_class',
      'coach',
      'seat',
      'from_code',
      'to_code',
      // Added by v19; listed here too so the v15 re-parse below can write
      // them when a pre-v15 database upgrades in one pass. v19 still checks
      // for each column before adding it, so either path ends in the same shape.
      'boarding_point',
      'chart_status',
      'berth',
      'train_name',
      'ticket_status',
    ]) {
      if (!await hasCol('reminders', col)) {
        await db.execute('ALTER TABLE reminders ADD COLUMN $col TEXT');
      }
    }
    await db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> settled = await txn.query(
        'reminders',
        columns: <String>['fingerprint'],
        where: "source = 'auto' AND status <> 'pending'",
      );
      final Set<String> settledFp = <String>{
        for (final Map<String, Object?> r in settled)
          if ((r['fingerprint'] as String?)?.isNotEmpty == true)
            r['fingerprint']! as String,
      };
      await txn.delete(
        'reminders',
        where: "source = 'auto' AND status = 'pending' AND fingerprint IS NOT NULL",
      );
      final List<Map<String, Object?>> messages = await txn.query(
        'messages',
        columns: <String>['id', 'sender', 'body', 'received_at', 'category'],
        where: 'deleted = 0 AND blocked = 0',
        orderBy: 'received_at ASC, id ASC',
      );
      final int now = DateTime.now().millisecondsSinceEpoch;
      for (final Map<String, Object?> m in messages) {
        final String cat = '${m['category'] ?? 'personal'}';
        if (cat == 'spam' || cat == 'promotion') continue;
        final int receivedAt = ((m['received_at'] as num?) ?? 0).toInt();
        final Reminder? rem = extractReminder(
          '${m['body'] ?? ''}',
          nowMs: receivedAt,
          category: cat,
        );
        if (rem == null) continue;
        final String? issuer = rem.issuer != null
            ? _normaliseIssuer(rem.issuer!)
            : _issuerOf(rem.title);
        final String fp = reminderFingerprint(
          kind: rem.kind,
          issuer: issuer,
          dueAt: rem.dueAt,
        );
        if (settledFp.contains(fp)) continue;
        await _upsertReminder(
          txn,
          messageId: ((m['id'] as num?) ?? 0).toInt(),
          reminder: rem,
          now: now,
          receivedAt: receivedAt,
        );
      }
    });
  }

  // -------------------------------------------------------------------------
  // settings
  // -------------------------------------------------------------------------

  Future<String?> getSetting(String key) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'settings',
      columns: <String>['value'],
      where: 'key = ?',
      whereArgs: <Object?>[key],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  /// Every setting in one query, for boot.
  ///
  /// Reading the eight boot preferences one by one was eight sequential
  /// round trips across the platform channel before the first frame could be
  /// drawn. The settings table holds a handful of rows; one read is cheaper than
  /// one round trip.
  Future<Map<String, String>> allSettings() async {
    final List<Map<String, Object?>> rows = await _db.query('settings');
    return <String, String>{
      for (final Map<String, Object?> row in rows)
        '${row['key']}': '${row['value'] ?? ''}',
    };
  }

  Future<void> setSetting(String key, String value) async {
    await _db.insert('settings', <String, Object?>{
      'key': key,
      'value': value,
    }, conflictAlgorithm: sql.ConflictAlgorithm.replace);
  }

  Future<void> deleteSetting(String key) async {
    await _db.delete('settings', where: 'key = ?', whereArgs: <Object?>[key]);
  }

  /// Drop every persisted UI snapshot (settings keys under [kUiCachePrefix]).
  ///
  /// Called after a backup restore, an erase, demo changes, and by background
  /// ingest — a snapshot must never outlive the data it described. `substr`
  /// rather than LIKE because `_` is a LIKE wildcard and the prefix has two.
  Future<void> clearUiCache() async {
    await _db.delete(
      'settings',
      where: 'substr(key, 1, ?) = ?',
      whereArgs: <Object?>[kUiCachePrefix.length, kUiCachePrefix],
    );
  }

  // -------------------------------------------------------------------------
  // ingest
  // -------------------------------------------------------------------------

  /// Import a batch of messages.
  ///
  /// One transaction for the batch, not one per message. A first sync on a phone
  /// with a few thousand SMS was a few thousand separate SQLite transactions —
  /// each its own fsync — which is the difference between a sweep that takes a
  /// moment and one that appears hung. The existence check also moves *inside*
  /// the transaction, so two writers cannot both pass it and then collide on the
  /// unique index.
  ///
  /// Returns how many rows were new.
  Future<int> ingestMany(
    List<SmsRecord> records, {
    required RulesEngine engine,
    List<UserRule> userRules = const <UserRule>[],
  }) async {
    if (records.isEmpty) return 0;
    final int now = DateTime.now().millisecondsSinceEpoch;
    lastIngestFailures.clear();
    return _db.transaction<int>((sql.Transaction txn) async {
      // Which external ids in this batch already exist, in chunks of 400 — one
      // query per chunk instead of a lookup per record. A 24-hour full sweep of
      // a 3,000-message inbox is nearly all existing rows, and 3,000 queries
      // inside one transaction is what made that sweep hold the database busy
      // for seconds and starve the inbox's first load behind it.
      final Set<String> knownExternal = <String>{};
      for (int i = 0; i < records.length; i += 400) {
        final List<String> chunk = <String>[
          for (int j = i; j < records.length && j < i + 400; j++) records[j].externalId,
        ];
        if (chunk.isEmpty) continue;
        final String marks = List<String>.filled(chunk.length, '?').join(',');
        final List<Map<String, Object?>> knownRows = await txn.rawQuery(
          'SELECT external_id FROM messages WHERE external_id IN ($marks)',
          chunk,
        );
        for (final Map<String, Object?> row in knownRows) {
          knownExternal.add('${row['external_id']}');
        }
      }
      // The sent-copy adoption below only has work to do when a local_sent_ row
      // exists. Asking that once lets a sweep of existing `sent_*` rows skip
      // before the adoption query, which is a table scan per record.
      final bool hasLocalSent = (await txn.rawQuery(
        "SELECT 1 AS hit FROM messages WHERE external_id LIKE 'local_sent\\_%' ESCAPE '\\' LIMIT 1",
      )).isNotEmpty;

      int inserted = 0;
      for (final SmsRecord record in records) {
        if (!hasLocalSent && knownExternal.contains(record.externalId)) continue;

        // A sent-folder copy of a message the owner just sent through SMSGrid
        // adopts the local row written at send time, so the conversation never
        // shows the same outgoing SMS twice. The provider stamps its own `date`
        // a few milliseconds after ours, so the match is on recipient, body and
        // a five-minute window rather than exact time.
        if (hasLocalSent && record.direction == 'out' && record.externalId.startsWith('sent_')) {
          final List<Map<String, Object?>> local = await txn.query(
            'messages',
            columns: <String>['id'],
            where: "external_id LIKE 'local_sent_%' AND direction = 'out' "
                "AND thread_key = ? AND body = ? "
                "AND received_at BETWEEN ? AND ?",
            whereArgs: <Object?>[
              senderKey(record.sender),
              record.body,
              record.receivedAt - 300000,
              record.receivedAt + 300000,
            ],
            orderBy: 'received_at DESC',
            limit: 1,
          );
          if (local.isNotEmpty) {
            final int localId = (local.first['id']! as num).toInt();
            final List<Map<String, Object?>> clash = await txn.query(
              'messages',
              columns: <String>['id'],
              where: 'external_id = ?',
              whereArgs: <Object?>[record.externalId],
              limit: 1,
            );
            if (clash.isEmpty) {
              await txn.update(
                'messages',
                <String, Object?>{'external_id': record.externalId},
                where: 'id = ?',
                whereArgs: <Object?>[localId],
              );
              knownExternal.add(record.externalId);
            } else {
              await txn.delete('messages', where: 'id = ?', whereArgs: <Object?>[localId]);
            }
            continue;
          }
        }

        // Already stored under this platform id: skip without another query.
        // Anything not in this set still goes through the content check below,
        // because the live receiver names an SMS by sender+time where the
        // provider sweep names it by platform id.
        if (knownExternal.contains(record.externalId)) continue;

        // Two dedupe keys on purpose.
        //
        // The ContentResolver sweep names a row by the provider's `_id`, while the
        // live receiver can only name it by sender and timestamp. The same SMS
        // therefore arrives under two different external ids, and matching on that
        // alone would store every message twice whenever both paths ran.
        final List<Map<String, Object?>> existing = await txn.query(
          'messages',
          columns: <String>['id'],
          where: 'external_id = ? OR (sender = ? AND received_at = ? AND body = ?)',
          whereArgs: <Object?>[
            record.externalId,
            record.sender,
            record.receivedAt,
            record.body,
          ],
          limit: 1,
        );
        if (existing.isNotEmpty) continue;

        // One message, one savepoint.
        //
        // A throw in here aborts the whole transaction, and the sweep is the app's
        // only way in: losing it means the inbox never fills and no code is ever
        // shown. No record is worth the other 4,000, so a failure rolls back to the
        // savepoint and keeps going. This is a last line of defence, not the fix:
        // the payment fold no longer produces a row the unique key rejects.
        await txn.execute('SAVEPOINT sgrid_record');
        try {
          if (await _ingestInTxn(txn, record, engine, userRules, now)) {
            inserted++;
            knownExternal.add(record.externalId);
          }
          await txn.execute('RELEASE sgrid_record');
        } catch (error) {
          await txn.execute('ROLLBACK TO sgrid_record');
          await txn.execute('RELEASE sgrid_record');
          final String failure =
              '${record.externalId} (${record.sender}): $error';
          lastIngestFailures.add(failure);
          debugPrint(
            'ingestMany: dropped one message, kept the batch — $failure',
          );
        }
      }
      return inserted;
    });
  }

  /// Insert one SMS. Convenience wrapper over [ingestMany] for single messages.
  Future<bool> ingest({
    required String externalId,
    required String sender,
    required String body,
    required int receivedAt,
    required RulesEngine engine,
    String direction = 'in',
    bool read = false,
    String? sim,
    List<UserRule> userRules = const <UserRule>[],
    String? threadName,
  }) async {
    final int inserted = await ingestMany(
      <SmsRecord>[
        SmsRecord(
          externalId: externalId,
          sender: sender,
          body: body,
          receivedAt: receivedAt,
          direction: direction,
          read: read,
          sim: sim,
          threadName: threadName,
        ),
      ],
      engine: engine,
      userRules: userRules,
    );
    return inserted > 0;
  }

  /// Classify, extract and write one message inside an existing transaction.
  Future<bool> _ingestInTxn(
    sql.Transaction txn,
    SmsRecord record,
    RulesEngine engine,
    List<UserRule> userRules,
    int now,
  ) async {
    final Classification classification = engine.classify(
      record.sender,
      record.body,
      userRules: userRules,
    );

    // The owner's own words are not evidence about their money.
    //
    // `extract()` answers "what did a sender just tell the owner": a code to type,
    // money that moved, a bill to pay, a parcel coming. All of that is somebody
    // else's voice. Applying it to the sent folder made a dinner-table text -
    // "I paid Rs 4,500 for the tickets, send me your half" - reduce the Money hero
    // by 4,500, and a note to a friend - "remember the bill is due on 18 Dec" -
    // arm an alarm that fires. A message the owner wrote is part of the
    // conversation and nothing more, so it stores its row and extracts nothing.
    final bool received = record.direction != 'out';
    final Entities entities = received
        ? extract(
            record.body,
            category: classification.category,
            nowMs: record.receivedAt,
            sender: record.sender,
          )
        : Entities();

    final int threadId = await _ensureThread(
      txn,
      address: record.sender,
      lastAt: record.receivedAt,
      category: classification.category,
      name: record.threadName,
      now: now,
    );

    // A thread the user blocked must not come back to life one message at a time.
    // The schema default wrote `blocked = 0`, and nothing consulted the thread, so
    // blocking a spammer emptied the inbox and the very next message from them
    // reappeared as ordinary mail while the thread stayed blocked. The category
    // follows the block for the same reason [blockThread] sets it: a blocked
    // sender's mail is spam, not whatever the classifier guessed.
    final List<Map<String, Object?>> threadRow = await txn.query(
      'threads',
      columns: <String>['blocked'],
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
      limit: 1,
    );
    final bool threadBlocked =
        threadRow.isNotEmpty &&
        ((threadRow.first['blocked'] as num?)?.toInt() ?? 0) == 1;

    final int messageId = await txn.insert('messages', <String, Object?>{
      'external_id': record.externalId,
      'thread_id': threadId,
      // The conversation this message belongs to, denormalised so a history query
      // is an indexed equality instead of a join per row.
      'thread_key': senderKey(record.sender),
      'sender': record.sender,
      'body': record.body,
      'received_at': record.receivedAt,
      'direction': record.direction,
      'sim': record.sim,
      'category': threadBlocked ? 'spam' : classification.category,
      'confidence': classification.confidence,
      'blocked': threadBlocked ? 1 : 0,
      'read': record.read ? 1 : 0,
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
      // A category the owner taught for this merchant wins over the parser's
      // guess on every later message from the same shop. Only the category is
      // learned — the amount, kind and account still come from the SMS.
      String? spendCategory = t.category;
      if (t.merchant != null && t.merchant!.trim().isNotEmpty) {
        final List<Map<String, Object?>> learned = await txn.query(
          'merchant_rules',
          columns: <String>['category'],
          where: 'merchant_key = ?',
          whereArgs: <Object?>[merchantKeyOf(t.merchant!)],
          limit: 1,
        );
        if (learned.isNotEmpty) {
          spendCategory = learned.first['category'] as String? ?? spendCategory;
        }
      }
      await txn.insert('transactions', <String, Object?>{
        'message_id': messageId,
        'direction': t.direction,
        // The four fields that keep a card spend, a card bill payment, a limit
        // and a balance apart. Without them the ledger cannot tell that ₹99,900 of
        // "available limit" is not ₹99,900 of spending.
        'kind': t.kind,
        'instrument': t.instrument,
        'method': t.method,
        'amount': t.amount,
        'currency': t.currency,
        'account': t.account,
        // The bank that owns the tail, written at ingest from the sender's brand
        // rather than guessed from the body. Without it the Money list could only
        // print `XX1547`, and the owner asked for "last 4 digit with what bank".
        //
        // A credit-card row keeps NULL: the same tail on a card is a *card*, and
        // its issuer already lives on the `cards` table. Writing the bank here too
        // would let one instrument appear as both a savings account and a card.
        // A null is otherwise honest — the brand is not one we can name, and
        // `accountLabel` falls back to the bare tail.
        'bank': t.instrument == 'credit_card'
            ? null
            : (bankForSender(record.sender) ?? bankFromBody(record.body)),
        'merchant': t.merchant,
        'category': spendCategory,
        'balance': t.balance,
        'available_limit': t.availableLimit,
        'due_amount': t.dueAmount,
        'occurred_at': t.occurredAt,
        'raw': t.raw,
        // Written here, not derived later: the raw text can always be re-read,
        // but a read path that recomputed this per query would parse every body
        // again on every screen. See [_applyV9] for what the column means.
        'cash_flow': t.cashFlow ? 1 : 0,
      });
    }

    final Reminder? r = entities.reminder;
    if (r != null) {
      await _upsertReminder(
        txn,
        messageId: messageId,
        reminder: r,
        now: now,
        receivedAt: record.receivedAt,
      );
    } else if (received) {
      // A RailOne / 139 PNR status reply may omit a parseable journey date; it
      // still updates the existing booking's status, coach/seat and chart state.
      final PnrStatus? status =
          extractPnrStatus(record.body, nowMs: record.receivedAt);
      if (status != null && status.hasStatus) {
        await _applyPnrStatusUpdate(txn, status, now: record.receivedAt);
      }
    }

    // Bookings that are not a dated journey (BookMyShow, RedBus invoice,
    // District/TicketNew orders, IRCTC UTS …) become booking cards. A dated one
    // becomes a travel reminder instead, so it gets the departure alarm the
    // IRCTC tickets get and does not appear twice in Trips.
    if (received && r?.kind != 'travel') {
      final Booking? booking = extractBooking(
        sender: record.sender,
        body: record.body,
        nowMs: record.receivedAt,
      );
      if (booking != null) {
        final int? eventAt = booking.eventAt;
        if (eventAt != null && eventAt > now) {
          final String title = booking.title.length > 120
              ? booking.title.substring(0, 120)
              : booking.title;
          await _upsertReminder(
            txn,
            messageId: messageId,
            reminder: Reminder(
              kind: 'travel',
              title: title,
              dueAt: eventAt,
              amount: null,
              notes: record.body.length > 200
                  ? record.body.substring(0, 200)
                  : record.body,
              issuer: 'booking:${booking.fingerprint}',
              fromStation: booking.from?.toUpperCase(),
              toStation: booking.to?.toUpperCase(),
            ),
            now: now,
            receivedAt: record.receivedAt,
          );
        } else {
          await _upsertBooking(txn, messageId: messageId, booking: booking, now: now);
        }
      }
    }

    // Card cycles. A repayment is checked before a bill: "payment received, total
    // due is now Rs 59,500" is both, and it must move the balance down rather than
    // restate the bill.
    final PaymentNotice? paid = paymentOf(
      record.body,
      nowMs: record.receivedAt,
    );
    if (paid != null) {
      // `recordCardPayment` owns the cash as well as the row: it is the only place
      // that knows whether this message is a new movement, the other side of one it
      // already has, or a restatement. It clears the flag on every sighting of a
      // movement except the one that owns it, so the hero cannot count one payment
      // twice and cannot lose it either — whichever of the two messages arrived
      // first.
      //
      // The flag comes from the message itself. `t.cashFlow` is false exactly for
      // the card issuer's confirmation, which reports the card's books, not an
      // account — so a confirmation's transaction row is the echo, and the bank
      // debit's row is the movement.
      await recordCardPayment(
        paid,
        paidAt: record.receivedAt,
        messageId: messageId,
        // Passed in so a debit the bank announces twice folds: the repeated alert
        // repeats the running balance, two real payments cannot.
        balanceAfter: t?.balance,
        // The account the balance belongs to, so an intervening credit can be
        // matched to it rather than to "any credit anywhere".
        balanceAccount: t?.account,
        movesCash: t?.cashFlow ?? true,
        executor: txn,
      );
    } else {
      final BillNotice? bill = billOf(record.body, nowMs: record.receivedAt);
      if (bill != null) {
        await upsertCardBill(bill, messageId: messageId, executor: txn);
      }
    }

    final InvestmentOrder? investment = received
        ? extractInvestment(record.body, sender: record.sender)
        : null;
    if (investment != null) {
      await txn.insert(
        'investments',
        <String, Object?>{
          'message_id': messageId,
          'name': investment.name,
          'kind': investment.kind,
          'action': investment.action,
          'amount': investment.amount,
          'units': investment.units,
          'nav': investment.nav,
          'created_at': now,
        },
        conflictAlgorithm: sql.ConflictAlgorithm.ignore,
      );
    }

    final CardLimits? limits = limitsOf(record.body);
    if (limits != null) {
      final int cardId = await ensureCard(limits.card, executor: txn);
      final Map<String, Object?> values = <String, Object?>{
        'limits_at': record.receivedAt,
        if (limits.totalLimit != null) 'total_limit': limits.totalLimit,
        if (limits.outstanding != null) 'outstanding': limits.outstanding,
      };
      await txn.update(
        'cards',
        values,
        where: 'id = ?',
        whereArgs: <Object?>[cardId],
      );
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
        'item_name': d.itemName,
        'cod_amount': d.codAmount,
        'agent_phone': d.agentPhone,
        'tracking_url': d.trackingUrl,
        'order_id': d.orderId,
      });
    }

    // A payment that matches an open bill reminder closes it. This is the
    // difference between a reminder list and a reminder *system*: the app stops
    // nagging the moment the money actually leaves.
    if (t != null) {
      await _resolvePaidReminders(txn, transaction: t, now: now);
    }

    return true;
  }

  /// Find or create the conversation for [address], and move its clock forward.
  ///
  /// The conversation is keyed on [senderKey] rather than on [address] itself.
  /// A real DLT header is `XX-BRAND-C`, where `XX-` is the carrier's route for
  /// this short code and `-C` is the category the operator assigned; the same
  /// bank therefore arrives under a dozen different headers, and keying on the raw
  /// one produced 678 threads for 378 real senders on the owner's phone. The raw
  /// address is still what is *stored* (`threads.address`), because that is what a
  /// reply has to be sent to and what the inbox row shows; the key is what decides
  /// which conversation a message belongs to.
  ///
  /// A blocked thread keeps `category = 'spam'` no matter what the classifier says
  /// about the arriving message. This used to overwrite it on every ingest, so a
  /// blocked sender's thread silently stopped looking blocked even while its
  /// `blocked` flag was still set — the two halves of the same decision disagreed.
  Future<int> _ensureThread(
    sql.Transaction txn, {
    required String address,
    required int lastAt,
    required String category,
    String? name,
    required int now,
  }) async {
    final String key = senderKey(address);
    final List<Map<String, Object?>> rows = await txn.query(
      'threads',
      columns: <String>['id', 'last_at', 'blocked'],
      where: 'thread_key = ?',
      whereArgs: <Object?>[key],
      orderBy: 'id ASC',
      limit: 1,
    );
    if (rows.isEmpty) {
      try {
        return await txn.insert('threads', <String, Object?>{
          'address': address,
          'thread_key': key,
          'name': name,
          'last_at': lastAt,
          'category': category,
          'created_at': now,
        });
      } on sql.DatabaseException {
        // A parallel writer won the race on `address`'s unique index between the
        // read and the insert. Re-read rather than losing the message.
        final List<Map<String, Object?>> again = await txn.query(
          'threads',
          columns: <String>['id'],
          where: 'thread_key = ?',
          whereArgs: <Object?>[key],
          limit: 1,
        );
        if (again.isNotEmpty) return (again.first['id']! as num).toInt();
        rethrow;
      }
    }
    final int id = rows.first['id']! as int;
    final int previous = (rows.first['last_at'] as int?) ?? 0;
    final bool blocked = ((rows.first['blocked'] as num?)?.toInt() ?? 0) == 1;
    if (lastAt >= previous) {
      // `address` is deliberately *not* rewritten to this message's spelling.
      // It carries a UNIQUE index, so following the newest spelling would collide
      // as soon as a second variant of the same sender had ever held its own row,
      // and every spelling of one short code routes to the same destination
      // anyway. The key is what groups; the address is what a reply is sent to.
      await txn.update(
        'threads',
        <String, Object?>{
          'last_at': lastAt,
          'category': blocked ? 'spam' : category,
        },
        where: 'id = ?',
        whereArgs: <Object?>[id],
      );
    }
    return id;
  }

  // -------------------------------------------------------------------------
  // reminders
  // -------------------------------------------------------------------------

  /// A stable key for "the same obligation", so twelve monthly statements from
  /// one card issuer produce one reminder that moves forward, not twelve.
  static String reminderFingerprint({
    required String kind,
    required String? issuer,
    required int? dueAt,
  }) {
    final String who = _normaliseIssuer(issuer ?? '');
    final String when = dueAt == null ? 'nodate' : _dayKey(dueAt);
    return '$kind|$who|$when';
  }

  static String _normaliseIssuer(String raw) {
    final String lower = raw.toLowerCase();
    final String stripped = lower.replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    // "HDFC Bank Credit Card" and "HDFC Bank" are the same obligation.
    return stripped
        .replaceAll(
          RegExp(r'\b(credit|debit|card|bank|ltd|limited|pvt|the)\b'),
          '',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }

  static String _dayKey(int epochMs) {
    // Reminder due dates are IST wall-clock times stored as true epochs; take
    // the IST calendar day so a 00:30 train does not key to yesterday in UTC.
    final DateTime d = istWallClock(epochMs);
    final String m = d.month.toString().padLeft(2, '0');
    final String day = d.day.toString().padLeft(2, '0');
    return '${d.year}-$m-$day';
  }

  /// Insert a reminder, or fold it into the pending one it duplicates.
  ///
  /// Two dedupe rules, in order:
  ///  1. identical fingerprint (same kind, same issuer, same due day) — the
  ///     statement was re-sent, or two messages describe the same bill;
  ///  2. same kind and issuer with a due date within three days — banks restate
  ///     a due date as "5th" in one SMS and "05-04-2026" in the next.
  static Future<void> _upsertReminder(
    sql.Transaction txn, {
    required int messageId,
    required Reminder reminder,
    required int now,
    required int receivedAt,
  }) async {
    final String? issuer = reminder.issuer != null
        ? _normaliseIssuer(reminder.issuer!)
        : _issuerOf(reminder.title);
    final String fingerprint = reminderFingerprint(
      kind: reminder.kind,
      issuer: issuer,
      dueAt: reminder.dueAt,
    );
    final Map<String, Object?> fields = <String, Object?>{
      'message_id': messageId,
      'title': reminder.title,
      'amount': reminder.amount,
      'notes': reminder.notes,
      'due_at': reminder.dueAt,
      'issuer': issuer,
      'ref_no': reminder.pnr,
      'vehicle_no': reminder.trainNo,
      'travel_class': reminder.travelClass,
      'coach': reminder.coach,
      'seat': reminder.seat,
      'from_code': reminder.fromStation,
      'to_code': reminder.toStation,
      'boarding_point': reminder.boardingPoint,
      'chart_status': reminder.chartStatus,
      'berth': reminder.berth,
      'train_name': reminder.trainName,
      'ticket_status': reminder.ticketStatus,
      'booking_status': reminder.bookingStatus,
      'pnr_checked_at': reminder.statusCheckedAt,
      'notify_at': _notifyAt(reminder.dueAt, now),
    };

    // A journey is identified by its PNR (or train/flight), not by a three-day
    // window: two unrelated trips two days apart are two reminders, while a
    // restated chart message or a 139 status reply for the same PNR updates one
    // row. For an update, a field the newer SMS does not mention keeps the old
    // value; the original source message and title stay attached so View SMS
    // opens the booking the reminder came from.
    final List<Map<String, Object?>> same = reminder.kind == 'travel' && issuer != null
        ? await txn.query(
            'reminders',
            columns: <String>['id', 'due_at', 'fingerprint', 'title'],
            where: "kind = 'travel' AND issuer = ? AND status = 'pending'",
            whereArgs: <Object?>[issuer],
            limit: 1,
          )
        : await txn.query(
            'reminders',
            columns: <String>['id', 'due_at', 'fingerprint', 'title'],
            where: 'fingerprint = ? AND status = ?',
            whereArgs: <Object?>[fingerprint, 'pending'],
            limit: 1,
          );
    if (same.isNotEmpty) {
      final int existingId = (same.first['id']! as num).toInt();
      if (reminder.kind == 'travel') {
        final List<Map<String, Object?>> full = await txn.query(
          'reminders',
          where: 'id = ?',
          whereArgs: <Object?>[existingId],
          limit: 1,
        );
        final Map<String, Object?> existing = full.isEmpty
            ? const <String, Object?>{}
            : full.first;
        final Map<String, Object?> merged = Map<String, Object?>.from(existing);
        void keepOrSet(String key, Object? incoming) {
          final bool empty = incoming == null ||
              (incoming is String && incoming.trim().isEmpty);
          if (!empty) merged[key] = incoming;
        }
        keepOrSet('title', reminder.title);
        keepOrSet('amount', reminder.amount);
        keepOrSet('notes', reminder.notes);
        keepOrSet('due_at', reminder.dueAt);
        keepOrSet('issuer', issuer);
        keepOrSet('ref_no', reminder.pnr);
        keepOrSet('vehicle_no', reminder.trainNo);
        keepOrSet('travel_class', reminder.travelClass);
        keepOrSet('coach', reminder.coach);
        keepOrSet('seat', reminder.seat);
        keepOrSet('from_code', reminder.fromStation);
        keepOrSet('to_code', reminder.toStation);
        keepOrSet('boarding_point', reminder.boardingPoint);
        keepOrSet('chart_status', reminder.chartStatus);
        keepOrSet('berth', reminder.berth);
        keepOrSet('train_name', reminder.trainName);
        keepOrSet('ticket_status', reminder.ticketStatus);
        keepOrSet('booking_status', reminder.bookingStatus);
        keepOrSet('pnr_checked_at', reminder.statusCheckedAt);
        keepOrSet('notify_at', fields['notify_at']);
        merged.remove('id');
        await txn.update(
          'reminders',
          merged,
          where: 'id = ?',
          whereArgs: <Object?>[existingId],
        );
        return;
      }
      await txn.update(
        'reminders',
        <String, Object?>{...fields, 'fingerprint': fingerprint},
        where: 'id = ?',
        whereArgs: <Object?>[same.first['id']],
      );
      return;
    }

    // Banks restate a due date as "5th" in one SMS and "05-04-2026" in the next;
    // only bills with a named issuer fold within three days. Generic "bill"
    // reminders and all travel rows never merge across unrelated obligations.
    if (reminder.kind == 'bill' &&
        issuer != null &&
        issuer.isNotEmpty &&
        issuer != 'bill' &&
        reminder.dueAt != null) {
      final List<Map<String, Object?>> near = await txn.query(
        'reminders',
        columns: <String>['id'],
        where: "kind = 'bill' AND issuer = ? AND status = 'pending' "
            'AND due_at IS NOT NULL AND ABS(due_at - ?) <= ?',
        whereArgs: <Object?>[issuer, reminder.dueAt, 3 * 86400000],
        limit: 1,
      );
      if (near.isNotEmpty) {
        await txn.update(
          'reminders',
          <String, Object?>{...fields, 'fingerprint': fingerprint},
          where: 'id = ?',
          whereArgs: <Object?>[near.first['id']],
        );
        return;
      }
    }

    await txn.insert('reminders', <String, Object?>{
      ...fields,
      'kind': reminder.kind,
      'status': 'pending',
      'created_at': now,
      'fingerprint': fingerprint,
      'source': 'auto',
    });
  }

  /// When to fire the alarm. A day before, never one second after the due
  /// instant, and never in the past — an alarm in the past is a notification
  /// that fires the moment the phone boots.
  ///
  /// A bill that arrives already due within the hour is the case this used to
  /// lose: it asked for "an hour from now" and, finding the due instant inside
  /// that hour, answered null — so the reminder was stored, listed, and never
  /// armed. Anything still in the future now gets a minute from now instead, which
  /// fires once and is not lost. Null is reserved for a due instant already gone.
  static int? _notifyAt(int? dueAt, int now, {int leadMinutes = 1440}) {
    if (dueAt == null) return null;
    if (dueAt <= now) return null;
    final int leadMs = leadMinutes.clamp(0, 60 * 24 * 30) * 60 * 1000;
    final int wanted = dueAt - leadMs;
    if (wanted > now) return wanted;
    final int soon = now + 60 * 60 * 1000;
    if (dueAt > soon) return soon;
    return now + 60 * 1000;
  }

  /// Exposed for `test/reminder_test.dart`, which is a pure-logic test and has no
  /// SQLite to ingest a reminder through.
  @visibleForTesting
  static int? notifyAt(int? dueAt, int now) => _notifyAt(dueAt, now);

  /// Pull the brand out of a reminder title ("HDFC Bank payment — ₹4,200").
  static String? _issuerOf(String? title) {
    if (title == null) return null;
    final String head = title.split('—').first.trim();
    final String cleaned = head
        .replaceAll(RegExp(r'\bpayment\b', caseSensitive: false), '')
        .trim();
    if (cleaned.length < 2) return null;
    // Normalise first: an issuer that normalises away to nothing ("Credit Card")
    // must not become a dedupe key or a payment match, or every card bill in the
    // inbox collapses into one reminder.
    final String normalised = _normaliseIssuer(cleaned);
    return normalised.length < 2 ? null : normalised;
  }

  /// Close bill reminders that this transaction pays.
  ///
  /// Matching is deliberately conservative: same normalised issuer, and either
  /// an amount within a rupee or no amount on the reminder at all. A payment to
  /// a different merchant must never silently close a bill.
  Future<void> _resolvePaidReminders(
    sql.Transaction txn, {
    required Transaction transaction,
    required int now,
  }) async {
    if (transaction.direction != 'debit' && transaction.direction != 'credit') {
      return;
    }
    final String? merchant = transaction.merchant;
    if (merchant == null || merchant.trim().isEmpty) return;
    final String key = _normaliseIssuer(merchant);
    if (key.length < 3) return;

    final List<Map<String, Object?>> open = await txn.query(
      'reminders',
      columns: <String>['id', 'issuer', 'amount'],
      where: "status = 'pending' AND kind = 'bill' AND issuer IS NOT NULL",
    );
    for (final Map<String, Object?> row in open) {
      final String issuer = (row['issuer'] as String?) ?? '';
      if (issuer.isEmpty) continue;
      if (!issuer.contains(key) && !key.contains(issuer)) continue;
      final double? amount = (row['amount'] as num?)?.toDouble();
      if (amount != null && (amount - transaction.amount).abs() > 1.0) continue;
      await txn.update(
        'reminders',
        <String, Object?>{'status': 'paid', 'paid_at': now},
        where: 'id = ?',
        whereArgs: <Object?>[row['id']],
      );
    }
  }

  /// A parcel that says "delivered" retires its own delivery reminder.
  /// Mark delivery reminders done once the parcel is delivered; returns how
  /// many rows changed so callers can refresh screens only when data moved.
  Future<int> resolveDeliveredParcels() async {
    return _db.rawUpdate(
      '''
      UPDATE reminders
         SET status = 'done', paid_at = ?
       WHERE status = 'pending' AND kind = 'delivery'
         AND message_id IN (SELECT message_id FROM deliveries WHERE status = 'delivered')
    ''',
      <Object?>[DateTime.now().millisecondsSinceEpoch],
    );
  }

  Future<int> addManualReminder({
    required String title,
    required int dueAt,
    String kind = 'custom',
    double? amount,
    String? notes,
    int? messageId,
    int leadMinutes = 1440,
    String? recurrence,
  }) async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    return _db.insert('reminders', <String, Object?>{
      'message_id': messageId ?? 0,
      'kind': kind,
      'title': title,
      'due_at': dueAt,
      'amount': amount,
      'status': 'pending',
      'notes': notes,
      'created_at': now,
      'fingerprint': 'manual|$title|$now',
      'issuer': _issuerOf(title),
      'source': 'manual',
      'notify_at': _notifyAt(dueAt, now, leadMinutes: leadMinutes),
      'lead_minutes': leadMinutes.clamp(0, 60 * 24 * 30),
      'recurrence': recurrence,
    });
  }

  Future<void> updateReminder(
    int id, {
    String? title,
    int? dueAt,
    double? amount,
    int? leadMinutes,
    String? recurrence,
    String? notes,
    bool clearRecurrence = false,
  }) async {
    final Map<String, Object?> values = <String, Object?>{};
    if (title != null) values['title'] = title;
    if (amount != null) values['amount'] = amount;
    if (notes != null) values['notes'] = notes;
    if (recurrence != null) values['recurrence'] = recurrence;
    if (clearRecurrence) values['recurrence'] = null;
    if (dueAt != null || leadMinutes != null) {
      final List<Map<String, Object?>> current = await _db.query(
        'reminders',
        columns: <String>['due_at', 'lead_minutes'],
        where: 'id = ?',
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (current.isNotEmpty) {
        final int? effectiveDue =
            dueAt ?? (current.first['due_at'] as num?)?.toInt();
        final int effectiveLead =
            leadMinutes ??
            ((current.first['lead_minutes'] as num?)?.toInt() ?? 1440);
        if (dueAt != null) values['due_at'] = dueAt;
        if (leadMinutes != null) {
          values['lead_minutes'] = effectiveLead.clamp(0, 60 * 24 * 30);
        }
        values['notify_at'] = _notifyAt(
          effectiveDue,
          DateTime.now().millisecondsSinceEpoch,
          leadMinutes: effectiveLead,
        );
      }
    }
    if (values.isEmpty) return;
    await _db.update(
      'reminders',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// Create the next occurrence of a monthly reminder once one is finished.
  ///
  /// The next due date is the same day next month (clamped to the month's last
  /// day, so a 31st bill becomes the 30th in November). Fingerprint includes the
  /// source row and the due instant, so running this twice cannot duplicate it.
  Future<int> advanceRecurringReminders() async {
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Map<String, Object?>> rows = await _db.query(
      'reminders',
      where: "recurrence = 'monthly' AND status IN ('done', 'paid') AND due_at IS NOT NULL",
    );
    int created = 0;
    for (final Map<String, Object?> row in rows) {
      if (await _spawnNextMonthly(_db, row, now)) created++;
    }
    return created;
  }

  static Future<bool> _spawnNextMonthly(
    sql.DatabaseExecutor db,
    Map<String, Object?> row,
    int now,
  ) async {
    final int? due = (row['due_at'] as num?)?.toInt();
    if (due == null) return false;
    DateTime next = _addOneMonth(DateTime.fromMillisecondsSinceEpoch(due));
    // A reminder left finished for months jumps to the next future occurrence
    // instead of resurrecting a year of missed months at once.
    while (next.millisecondsSinceEpoch <= now) {
      next = _addOneMonth(next);
    }
    final int nextDue = next.millisecondsSinceEpoch;
    final String fingerprint = 'recurring|${row['id']}|$nextDue';
    final List<Map<String, Object?>> existing = await db.query(
      'reminders',
      columns: <String>['id'],
      where: 'fingerprint = ?',
      whereArgs: <Object?>[fingerprint],
      limit: 1,
    );
    if (existing.isNotEmpty) return false;
    final int lead = ((row['lead_minutes'] as num?)?.toInt() ?? 1440).clamp(
      0,
      60 * 24 * 30,
    );
    await db.insert('reminders', <String, Object?>{
      'message_id': row['message_id'] ?? 0,
      'kind': row['kind'],
      'title': row['title'],
      'due_at': nextDue,
      'amount': row['amount'],
      'status': 'pending',
      'notes': row['notes'],
      'created_at': now,
      'fingerprint': fingerprint,
      'issuer': row['issuer'],
      'source': row['source'] ?? 'manual',
      'notify_at': _notifyAt(nextDue, now, leadMinutes: lead),
      'lead_minutes': lead,
      'recurrence': 'monthly',
    });
    return true;
  }

  static DateTime _addOneMonth(DateTime d) {
    final DateTime first = DateTime(d.year, d.month + 1, 1);
    final int lastDay = DateTime(first.year, first.month + 1, 0).day;
    final int day = d.day > lastDay ? lastDay : d.day;
    return DateTime(first.year, first.month, day, d.hour, d.minute, d.second);
  }

  Future<void> deleteReminder(int id) async {
    await _db.delete('reminders', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  /// Spend rows read by the subscription detector.
  ///
  /// One row per spend, joined to its message so the latest charge can open the
  /// SMS it came from. Card purchases are included: a subscription charged to a
  /// credit card is still a commitment. `_kTxnLive` and the live-message filter
  /// keep excluded rows and hidden messages out, as everywhere else.
  Future<List<Map<String, Object?>>> subscriptionCandidates() async {
    return _db.rawQuery('''
      SELECT t.id, t.merchant, t.amount, t.category, t.occurred_at,
             t.bank, t.account,
             m.id AS message_id_ref, m.sender AS sender, m.body AS body,
             m.received_at AS received_at, m.category AS message_category,
             m.thread_id AS thread_id
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE t.kind = 'spend' AND COALESCE(t.excluded, 0) = 0
         AND t.amount > 0 AND t.occurred_at IS NOT NULL
         AND ${_Live.whereOn('m')}
       ORDER BY t.occurred_at ASC, t.id ASC
    ''');
  }

  /// Credit rows read by the payday detector: real income, not card payments
  /// or internal wallet loads. Joined for the message body ("Salary credited").
  Future<List<Map<String, Object?>>> incomeCandidates() async {
    return _db.rawQuery('''
      SELECT t.id, t.amount, t.occurred_at, t.kind, t.direction,
             t.raw AS raw, m.body AS body
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE t.direction = 'credit' AND t.kind = 'income'
         AND COALESCE(t.excluded, 0) = 0 AND t.occurred_at IS NOT NULL
         AND ${_Live.whereOn('m')}
       ORDER BY t.occurred_at ASC, t.id ASC
    ''');
  }

  Future<List<Map<String, Object?>>> reminders({
    bool pendingOnly = true,
    String? kind,
  }) async {
    final List<String> where = <String>[
      // A reminder whose message is hidden is not outstanding business: the user
      // hid the SMS, so the obligation it described is not theirs to see. Manual
      // reminders have no message and are always live.
      _Live.orNoMessage('message_id'),
    ];
    final List<Object?> args = <Object?>[];
    if (pendingOnly) {
      where.add("status = 'pending'");
    }
    if (kind != null) {
      where.add('kind = ?');
      args.add(kind);
    }
    return _db.query(
      'reminders',
      where: where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy:
          'CASE WHEN due_at IS NULL THEN 1 ELSE 0 END, due_at ASC, id DESC',
    );
  }

  /// Reminders whose alarm should be live, for the scheduler.
  ///
  /// Muted and blocked senders are filtered out here rather than at the UI, so a
  /// user who muted a bank for two weeks stops getting woken by it — and the
  /// database is the only place that decision has to be honoured. A hidden message
  /// stops alarming for the same reason: the owner hid the SMS, so the alarm it
  /// created is a notification about something they asked not to see.
  Future<List<Map<String, Object?>>> schedulableReminders() async {
    return _db.rawQuery(
      '''
      SELECT r.* FROM reminders r
        LEFT JOIN messages m ON m.id = r.message_id
        LEFT JOIN threads t ON t.id = m.thread_id
       WHERE r.status = 'pending' AND r.notify_at IS NOT NULL AND r.notify_at > ?
         AND COALESCE(t.muted, 0) = 0
         AND COALESCE(t.blocked, 0) = 0
         AND (r.message_id = 0 OR (m.deleted = 0 AND m.blocked = 0))
       ORDER BY r.notify_at ASC
    ''',
      <Object?>[DateTime.now().millisecondsSinceEpoch],
    );
  }

  // -------------------------------------------------------------------------
  // reads
  // -------------------------------------------------------------------------

  /// Highest message row id, used to find rows a batch just added.
  Future<int> maxMessageId() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT MAX(id) AS id FROM messages',
    );
    return (rows.first['id'] as int?) ?? 0;
  }

  /// How many messages the inbox holds.
  ///
  /// Counts what the list would show, so hidden and blocked rows are both out. This
  /// used to count `deleted = 0` only, which meant blocking a sender emptied the
  /// list and left the counter saying one — the empty state and the header
  /// disagreed about the same database.
  ///
  /// [archived] counts the archived list instead of the live one, so the pill's
  /// badge and the list behind it cannot disagree either.
  Future<int> messageCount({bool archived = false}) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages m '
      'WHERE ${_Filter(archivedOnly: archived).where('m')}',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Jio messages that could carry a daily-data reading.
  ///
  /// Filtered by sender brand and the "GB" token so the parser only sees Jio
  /// traffic, newest last. Parsing and validation live in `core/jio_data.dart`;
  /// this query deliberately over-includes (recharges, total-data packs) because
  /// the parser rejects anything that is not a daily usage alert.
  Future<List<Map<String, Object?>>> jioDataMessages() async {
    return _db.rawQuery('''
      SELECT id, sender, body, received_at
        FROM messages
       WHERE deleted = 0 AND blocked = 0
         AND UPPER(sender) LIKE '%JIO%'
         AND body LIKE '%GB%'
       ORDER BY received_at ASC, id ASC
    ''');
  }

  /// Carrier messages that can identify the owner's operator and current plan:
  /// recharges, plan-expiry reminders, daily-quota alerts and operator welcome
  /// / plan notices. Over-includes on purpose; `advisePnrSms` reads only the
  /// messages that carry a recharge, reminder or quota reading.
  ///
  /// Newest first, capped so opening the PNR Status dialog never scans an
  /// unbounded mailbox. The cap is generous enough to keep a recent recharge
  /// (weeks or months old) above the daily usage alerts that follow it.
  Future<List<Map<String, Object?>>> smsPlanMessages() async {
    return _db.rawQuery('''
      SELECT id, sender, body, received_at
        FROM messages
       WHERE deleted = 0 AND blocked = 0
         AND (
           UPPER(sender) LIKE '%JIO%' OR UPPER(sender) LIKE '%AIRTEL%'
           OR UPPER(sender) LIKE '%VILOTP%' OR UPPER(sender) LIKE '%VODAFONE%'
           OR UPPER(sender) LIKE '%IDEA%' OR UPPER(sender) LIKE '%VIAPP%'
           OR UPPER(sender) LIKE '%MYVI%'
           OR body LIKE '%Jio%' OR body LIKE '%Airtel%'
           OR body LIKE '%Vi number%' OR body LIKE '%MyVi%'
           OR body LIKE '%Vodafone Idea%'
         )
         AND (
           body LIKE '%recharge%' OR body LIKE '%Recharge%'
           OR body LIKE '%plan%' OR body LIKE '%Plan%'
           OR body LIKE '%quota%' OR body LIKE '%Quota%'
           OR body LIKE '%Daily%' OR body LIKE '%daily%'
           OR body LIKE '%GB%' OR body LIKE '%sms%' OR body LIKE '%SMS%'
           OR body LIKE '%valid%' OR body LIKE '%Valid%'
           OR body LIKE '%₹%' OR body LIKE '%Rs%'
           OR body LIKE '%எண்%' OR body LIKE '%பிளான்%' OR body LIKE '%ரீசார்ஜ்%'
         )
       ORDER BY received_at DESC, id DESC
       LIMIT 1200
    ''');
  }

  /// One page of the inbox, enriched with everything a row needs to render.
  ///
  /// The subqueries are correlated but hit the per-message indexes added in
  /// [_createV1], so a page costs a handful of index lookups per row instead of
  /// a table scan. They exist because the alternative — a query per visible row
  /// from the widget — is how an inbox janks while scrolling.
  ///
  /// Always strict reverse chronology: `received_at DESC, id DESC`. The second
  /// key keeps equal timestamps — which bank bursts produce constantly — in a
  /// stable, repeatable order.
  Future<List<Map<String, Object?>>> messages({
    String? category,
    bool? unread,
    bool? starred,
    String? search,
    int limit = kDefaultPageSize,
    int offset = 0,
    bool archived = false,
    bool blockedOnly = false,
    int? sinceMs,
    int? untilMs,
    double? minAmount,
    double? maxAmount,
  }) async {
    final _Filter f = _Filter(
      category: category,
      unread: unread,
      starred: starred,
      search: search,
      archivedOnly: archived,
      blockedOnly: blockedOnly,
      sinceMs: sinceMs,
      untilMs: untilMs,
      minAmount: minAmount,
      maxAmount: maxAmount,
    );
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<Object?> args = <Object?>[now, now, ...f.args, limit, offset];
    return _db.rawQuery('''
      SELECT m.*, t.name AS thread_name, t.muted AS thread_muted,
             (SELECT COUNT(*) FROM codes c
               WHERE c.message_id = m.id AND c.used = 0 AND c.expires_at > ?) AS live_codes,
             (SELECT MIN(c.expires_at) FROM codes c
               WHERE c.message_id = m.id AND c.used = 0 AND c.expires_at > ?) AS next_code_expiry,
             (SELECT MIN(r.due_at) FROM reminders r
               WHERE r.message_id = m.id AND r.status = 'pending') AS next_due_at,
             (SELECT r.kind FROM reminders r
               WHERE r.message_id = m.id AND r.status = 'pending'
               ORDER BY r.due_at ASC LIMIT 1) AS reminder_kind,
             (SELECT d.status FROM deliveries d
               WHERE d.message_id = m.id ORDER BY d.id DESC LIMIT 1) AS parcel_status,
             (SELECT tr.amount FROM transactions tr
               WHERE tr.message_id = m.id LIMIT 1) AS txn_amount,
             (SELECT tr.direction FROM transactions tr
               WHERE tr.message_id = m.id LIMIT 1) AS txn_direction
        FROM messages m LEFT JOIN threads t ON t.id = m.thread_id
       WHERE ${f.where('m')}
       ORDER BY m.received_at DESC, m.id DESC
       LIMIT ? OFFSET ?
    ''', args);
  }

  /// Total rows matching the same filter, so the UI can say "60 of 3,120".
  Future<int> messageTotal({
    String? category,
    bool? unread,
    bool? starred,
    String? search,
    bool archived = false,
    bool blockedOnly = false,
    int? sinceMs,
    int? untilMs,
    double? minAmount,
    double? maxAmount,
  }) async {
    final _Filter f = _Filter(
      category: category,
      unread: unread,
      starred: starred,
      search: search,
      archivedOnly: archived,
      blockedOnly: blockedOnly,
      sinceMs: sinceMs,
      untilMs: untilMs,
      minAmount: minAmount,
      maxAmount: maxAmount,
    );
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages m LEFT JOIN threads t ON t.id = m.thread_id '
      'WHERE ${f.where('m')}',
      f.args,
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Per-category counts for the filter pills.
  ///
  /// [search] is threaded through so the counts describe the list the user is
  /// actually looking at; without it a search for one bank still showed "33
  /// transactions" above a list of two.
  Future<Map<String, int>> countsByCategory({String? search}) async {
    final _Filter filter = _Filter(search: search);
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT category, COUNT(*) AS n FROM messages '
      'WHERE ${filter.where('messages')} GROUP BY category',
      filter.args,
    );
    final Map<String, int> counts = <String, int>{
      for (final String c in kCategories) c: 0,
    };
    for (final Map<String, Object?> row in rows) {
      final String? key = row['category'] as String?;
      if (key == null) continue;
      counts[key] = ((counts[key] ?? 0) + ((row['n'] as int?) ?? 0));
    }
    return counts;
  }

  /// How far the device inbox has been read, in epoch ms.
  ///
  /// Deliberately restricted to rows that came from the device. Using
  /// `MAX(received_at)` over everything meant that loading the demo inbox — whose
  /// messages are dated months ahead of a fresh install — pushed this window past
  /// the user's real messages, and nothing older than the demo ever imported.
  Future<int?> deviceHighWaterMark() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      "SELECT MAX(received_at) AS newest FROM messages "
      "WHERE external_id LIKE 'sms\\_%' ESCAPE '\\'",
    );
    final Object? newest = rows.first['newest'];
    if (newest is int && newest > 0) return newest;
    return null;
  }

  /// Soft-delete device messages that no longer exist on the phone.
  ///
  /// Call this only with the *complete* set of ids from a full inbox read: passing
  /// a partial page would delete everything outside the page. Rows are marked
  /// deleted rather than removed, so a later sync cannot resurrect them and the
  /// user's "hide" decisions survive.
  ///
  /// This is an **inbox** reconcile: the caller reads `content://sms/inbox` and
  /// passes the ids it saw, so a row the owner sent is never evidence about what
  /// is still on the phone. Both conditions below are deliberate —
  /// `external_id LIKE 'sms\_%'` because outbound rows carry `sent_` (a device id
  /// is unique only within its own provider, so the two prefixes must differ), and
  /// `direction = 'in'` so the guard is stated in the query instead of being
  /// implied by an id prefix a future widening could quietly drop. Without it,
  /// adding a second read (the sent folder) would have to keep remembering that a
  /// reconcile built from one folder must not speak for the other.
  Future<int> reconcileDeviceMessages(Set<String> presentExternalIds) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      "SELECT id, external_id FROM messages "
      "WHERE external_id LIKE 'sms\\_%' ESCAPE '\\' AND direction = 'in' AND deleted = 0",
    );
    final List<Object?> gone = <Object?>[
      for (final Map<String, Object?> row in rows)
        if (!presentExternalIds.contains(row['external_id'])) row['id'],
    ];
    if (gone.isEmpty) return 0;
    await _db.transaction((sql.Transaction txn) async {
      // Chunked so a large reconcile cannot blow SQLite's variable limit.
      for (int i = 0; i < gone.length; i += 400) {
        final List<Object?> chunk = gone.sublist(
          i,
          i + 400 > gone.length ? gone.length : i + 400,
        );
        final String marks = List<String>.filled(chunk.length, '?').join(',');
        await txn.rawUpdate(
          'UPDATE messages SET deleted = 1 WHERE id IN ($marks)',
          chunk,
        );
      }
    });
    return gone.length;
  }

  Future<int> unreadCount() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE deleted = 0 AND blocked = 0 AND read = 0',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Move one reminder's alarm, leaving when it is due and whether it is owed.
  ///
  /// `due_at` is a fact about the bill and `status` is whether the owner still owes
  /// it. Neither is the answer to "remind me again later", so a snooze writes only
  /// `notify_at`. Writing `due_at` would silently move the due date on screen and
  /// make the Due tab lie about when the money is needed.
  ///
  /// A snooze on a reminder that has already been paid or dismissed is refused
  /// rather than resurrected: `status` stays whatever it was, so the row comes back
  /// from this call exactly as pending as it went in.
  Future<bool> snoozeReminder(int reminderId, int untilMs) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'reminders',
      columns: <String>['id', 'status'],
      where: 'id = ?',
      whereArgs: <Object?>[reminderId],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    if ('${rows.first['status']}' != 'pending') return false;
    await _db.update(
      'reminders',
      <String, Object?>{'notify_at': untilMs},
      where: 'id = ?',
      whereArgs: <Object?>[reminderId],
    );
    return true;
  }

  /// The alarms that are actually armed, soonest first, for the Settings row.
  ///
  /// This is the honest counterpart to a notification claim. `SCHEDULE_EXACT_ALARM`
  /// can be revoked by the system without the app being told, and a reminder whose
  /// alarm was never armed looks identical to one that will ring — from inside the
  /// app there is no difference at all. Listing the real `notify_at` values lets the
  /// owner check the app's work against their own memory, and an empty list means
  /// nothing will ring tonight, which is worth knowing before it happens.
  Future<List<Map<String, Object?>>> nextAlarms({
    int limit = 3,
    int? nowMs,
  }) async {
    final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return _db.rawQuery(
      '''
      SELECT r.id, r.kind, r.title, r.notify_at, r.due_at, r.amount
        FROM reminders r
        LEFT JOIN messages m ON m.id = r.message_id
        LEFT JOIN threads t ON t.id = m.thread_id
       WHERE r.status = 'pending' AND r.notify_at IS NOT NULL AND r.notify_at > ?
         AND COALESCE(t.muted, 0) = 0
         AND COALESCE(t.blocked, 0) = 0
         AND (r.message_id = 0 OR (m.deleted = 0 AND m.blocked = 0))
       ORDER BY r.notify_at ASC
       LIMIT ?
    ''',
      <Object?>[now, limit],
    );
  }

  /// Journeys that have not happened yet, soonest first.
  ///
  /// A boarding time is the one reminder where being late is unrecoverable, so it
  /// gets a banner of its own at the top of the inbox rather than waiting in Due.
  ///
  /// A hidden travel SMS drops its journey here for the same reason it drops out of
  /// [reminders]: the banner is a card pointing at that message, and the owner hid
  /// it. This was the one read the hide cascade missed — a flight the user had
  /// hidden kept a boarding banner at the top of the inbox.
  /// Bookings/outings joined to their source SMS: soonest stated event first,
  /// then newest confirmation. Live messages only — hiding a message hides the
  /// booking it produced, like every other derived row.
  Future<List<Map<String, Object?>>> bookingsWithSource({int limit = 80}) async {
    return _db.rawQuery("""
      SELECT b.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,
             m.received_at AS received_at
        FROM bookings b JOIN messages m ON m.id = b.message_id
       WHERE ${_Live.whereOn('m')}
       ORDER BY (b.event_at IS NULL) ASC, b.event_at ASC, m.received_at DESC
       LIMIT ?
    """, <Object?>[limit]);
  }

  Future<List<Map<String, Object?>>> upcomingTravel({
    required int nowMs,
  }) async {
    return _db.rawQuery(
      '''
      SELECT r.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,
             m.received_at AS received_at
        FROM reminders r
        JOIN messages m ON m.id = r.message_id
       WHERE r.kind = 'travel'
         AND r.status = 'pending'
         AND r.due_at IS NOT NULL
         AND r.due_at > ?
         AND ${_Live.whereOn('m')}
       ORDER BY r.due_at ASC
       LIMIT 30
    ''',
      <Object?>[nowMs - 6 * 3600000],
    );
  }

  /// Journeys that have departed within [windowMs] (newest first), used for the
  /// Inbox's post-departure "Hope you had a pleasant journey!" card.
  ///
  /// Kept separate from `upcomingTravel` so that query's six-hour boarding
  /// grace window and existing callers stay unchanged. Hidden messages hide
  /// their journey here too.
  Future<List<Map<String, Object?>>> recentlyDepartedTravel({
    required int nowMs,
    int windowMs = kJourneyGreetingWindowMs,
  }) async {
    return _db.rawQuery(
      '''
      SELECT r.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,
             m.received_at AS received_at
        FROM reminders r
        JOIN messages m ON m.id = r.message_id
       WHERE r.kind = 'travel'
         AND r.status = 'pending'
         AND r.due_at IS NOT NULL
         AND r.due_at <= ?
         AND r.due_at >= ?
         AND ${_Live.whereOn('m')}
       ORDER BY r.due_at DESC
       LIMIT 10
    ''',
      <Object?>[nowMs, nowMs - windowMs],
    );
  }

  Future<List<Map<String, Object?>>> activeCodes({required int nowMs}) async {
    return _db.rawQuery(
      '''
      SELECT c.*, m.sender AS sender, m.body AS body, m.received_at AS received_at
        FROM codes c
        JOIN messages m ON m.id = c.message_id
       WHERE c.used = 0 AND c.expires_at IS NOT NULL AND c.expires_at > ?
         AND m.deleted = 0 AND m.blocked = 0
       ORDER BY c.expires_at ASC
    ''',
      <Object?>[nowMs],
    );
  }

  /// Codes worth raising a notification for: about to expire, newest sweep first.
  ///
  /// `NotificationBridge.showNow()` had no caller at all, because nothing in the
  /// data layer could answer "which code should be on the lock screen right now?".
  /// The window is deliberately narrow — a code that expires within ten minutes is
  /// the only one a person can still act on — and capped at three, so a burst of
  /// OTPs from one bank does not bury the shade. Soonest first, because the one
  /// about to die is the one that matters.
  ///
  /// Reports only what a caller may notify about; posting is the UI layer's job, so
  /// this stays testable without a platform channel.
  Future<List<Map<String, Object?>>> recentlyLiveCodes({
    required int nowMs,
    int windowMs = kOtpNotifyWindowMs,
    int limit = 3,
  }) async {
    return _db.rawQuery(
      '''
      SELECT c.*, m.sender AS sender, m.body AS body, m.received_at AS received_at
        FROM codes c
        JOIN messages m ON m.id = c.message_id
       WHERE c.used = 0
         AND c.expires_at IS NOT NULL
         AND c.expires_at > ?
         AND c.expires_at <= ? + ?
         AND m.deleted = 0 AND m.blocked = 0
       ORDER BY c.expires_at ASC, c.id ASC
       LIMIT ?
    ''',
      <Object?>[nowMs, nowMs, windowMs, limit],
    );
  }

  /// Totals for the Money tab.
  ///
  /// `debit`, `credit`, `card_payments` and `loan_payments` are the breakdown the
  /// screen already prints, unchanged. `net` is kept so the current UI keeps
  /// working, but it is **not the truth**: it subtracts only `kind = 'spend'`, so
  /// a card bill payment, an EMI and an ATM withdrawal all vanish from it.
  /// `cash_net` is the figure that is right — money in minus money out of the
  /// accounts themselves, ignoring card-side echoes of a movement the bank
  /// already reported. See [isCashFlow].
  Future<Map<String, Object?>> ledgerSummary({int? sinceMs}) async {
    // Hidden and blocked messages are not spending: the owner hid the SMS because
    // the parse was wrong, which is exactly the case where leaving the number in
    // makes the passbook unfixable.
    final String live = _Live.whereOn('m');
    final String where = sinceMs != null
        ? 'WHERE t.occurred_at >= ? AND $live AND $_kTxnLive'
        : 'WHERE $live AND $_kTxnLive';
    final List<Object?> args = sinceMs != null
        ? <Object?>[sinceMs]
        : <Object?>[];
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT             COALESCE(SUM(CASE WHEN t.direction = 'debit' AND t.kind = 'spend' THEN t.amount END), 0) AS debit,
             -- Internal pocket moves (slice Store/Emergency fund -> savings) are stored as
             -- credit transfers to keep the account history honest, but they are not
             -- money received from outside: exclude transfers from the received total
             -- so the Spending hero does not show an internal shuffle as income.
             COALESCE(SUM(CASE WHEN t.direction = 'credit' AND t.kind <> 'transfer' THEN t.amount END), 0) AS credit,
             -- The breakdown is read straight off `card_payments` — the table that has
             -- one row per movement — not off `transactions`, which carries a row for
             -- every message. A payment seen from both sides leaves two transaction
             -- rows and one payment row, so summing transactions printed 12,000 under
             -- a hero saying 6,000. Hidden messages drop out, as they do everywhere.
             --
             -- The window is `cash_at`, the instant the money left the account, not
             -- `paid_at`, the instant the issuer printed its paperwork. The hero
             -- windows the bank's own `occurred_at`; a payment confirmed at 08:00 and
             -- debited at 14:00 used to sit outside a window the hero counted it
             -- inside, and one screen read "−₹6,000" above "₹0". Every write path
             -- sets `cash_at` and the v11 migration backfilled it for every existing
             -- row, so there is no NULL case to coalesce away — and the invariant is
             -- tested (`card_fold_order_test.dart`: every row records when its money
             -- moved) rather than papered over with a fallback nobody can reach.
             COALESCE((SELECT SUM(p.amount) FROM card_payments p
                        WHERE ${_Live.childIsLive('p')}
                          AND ${_kPaymentOwnsCash('p')}
                          AND p.cash_at >= COALESCE(?, 0)), 0) AS card_payments,
             COALESCE(SUM(CASE WHEN t.kind = 'loan_payment' AND t.cash_flow = 1 THEN t.amount END), 0) AS loan_payments,
             COALESCE(SUM(CASE WHEN t.kind = 'withdrawal' AND t.cash_flow = 1 THEN t.amount END), 0) AS withdrawals,
             COALESCE(SUM(CASE WHEN t.cash_flow = 1 AND t.direction = 'credit' THEN t.amount
                               WHEN t.cash_flow = 1 THEN -t.amount
                               ELSE 0 END), 0) AS cash_net,
             -- The caption reads "N movements parsed from bank SMS", so it counts what
             -- the Movements list draws: every non-payment row, plus one row per card
             -- payment that owns its cash (the list reads those from `card_payments`,
             -- where one movement is one row). Counting `transactions` alone printed
             -- "2 movements" over a list of one and a hero of one — three numbers for
             -- one payment on one screen.
             SUM(CASE WHEN t.kind <> 'card_payment' THEN 1 ELSE 0 END) AS count,
             -- `card_payments` rows are the other half of the same list. Counted here
             -- with the same live and cash-ownership predicate the tile and the list
             -- use, so the caption is the sum of the two halves and cannot drift.
             (SELECT COUNT(*) FROM card_payments p
               WHERE ${_Live.childIsLive('p')}
                 AND ${_kPaymentOwnsCash('p')}
                 AND p.cash_at >= COALESCE(?, 0)) AS card_payment_count
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       $where
    ''',
      <Object?>[...args, sinceMs, sinceMs],
    );
    final Map<String, Object?> row = rows.first;
    final double debit = (row['debit'] as num?)?.toDouble() ?? 0;
    final double credit = (row['credit'] as num?)?.toDouble() ?? 0;
    return <String, Object?>{
      'debit': debit,
      'credit': credit,
      'card_payments': (row['card_payments'] as num?)?.toDouble() ?? 0,
      'loan_payments': (row['loan_payments'] as num?)?.toDouble() ?? 0,
      'withdrawals': (row['withdrawals'] as num?)?.toDouble() ?? 0,
      'net': credit - debit,
      'cash_net': (row['cash_net'] as num?)?.toDouble() ?? 0,
      'count':
          ((row['count'] as num?)?.toInt() ?? 0) +
          ((row['card_payment_count'] as num?)?.toInt() ?? 0),
    };
  }

  /// Debits grouped by day, for the spend chart. Ascending, gaps omitted.
  ///
  /// `day` is the **local** day start, not the UTC one. Flooring in SQL
  /// (`occurred_at / 86400000 * 86400000`) rounds to UTC midnight, and every
  /// screen that reads this keys on local midnight — so on India time a spend at
  /// 02:00 landed in yesterday's bar, and today's bar stayed empty until 05:30.
  /// The bucketing happens in Dart, over rows the query has already narrowed by
  /// the window, because SQLite does not know the phone's zone.
  Future<List<Map<String, Object?>>> spendByDay({required int sinceMs}) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT t.occurred_at AS occurred_at, t.amount AS amount
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE t.kind = 'spend' AND t.occurred_at >= ?
         AND $_kTxnLive
         AND ${_Live.whereOn('m')}
       ORDER BY t.occurred_at ASC
    ''',
      <Object?>[sinceMs],
    );
    final Map<int, double> amountByDay = <int, double>{};
    final Map<int, int> countByDay = <int, int>{};
    for (final Map<String, Object?> row in rows) {
      final int at = (row['occurred_at'] as num?)?.toInt() ?? 0;
      final double amount = (row['amount'] as num?)?.toDouble() ?? 0;
      final int day = localDayStartMs(at);
      amountByDay[day] = (amountByDay[day] ?? 0) + amount;
      countByDay[day] = (countByDay[day] ?? 0) + 1;
    }
    final List<int> days = amountByDay.keys.toList()..sort();
    return <Map<String, Object?>>[
      for (final int day in days)
        <String, Object?>{
          'day': day,
          'amount': amountByDay[day],
          'count': countByDay[day],
        },
    ];
  }

  /// Debits grouped by local calendar month from [sinceMs] on, oldest first.
  Future<List<Map<String, Object?>>> spendByMonth({required int sinceMs}) async {
    final List<Map<String, Object?>> dayRows =
        await spendByDay(sinceMs: sinceMs);
    final Map<int, double> amount = <int, double>{};
    final Map<int, int> count = <int, int>{};
    for (final Map<String, Object?> row in dayRows) {
      final int d = (row['day'] as num?)?.toInt() ?? 0;
      final DateTime dt = DateTime.fromMillisecondsSinceEpoch(d);
      final int key = DateTime(dt.year, dt.month, 1).millisecondsSinceEpoch;
      amount[key] = (amount[key] ?? 0) + ((row['amount'] as num?) ?? 0).toDouble();
      count[key] = (count[key] ?? 0) + ((row['count'] as num?) ?? 0).toInt();
    }
    final List<int> keys = amount.keys.toList()..sort();
    return <Map<String, Object?>>[
      for (final int k in keys)
        <String, Object?>{'day': k, 'amount': amount[k], 'count': count[k]},
    ];
  }

  /// Spending movements between two instants, for a month drill-down.
  Future<List<Map<String, Object?>>> spendBetween({
    required int startMs,
    required int endMs,
  }) async {
    return _db.rawQuery(
      'SELECT t.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,'
      '       m.received_at AS received_at, m.category AS message_category,'
      '       m.starred AS starred, m.thread_id AS thread_id'
      "  FROM transactions t JOIN messages m ON m.id = t.message_id"
      " WHERE t.kind = 'spend' AND t.occurred_at >= ? AND t.occurred_at < ?"
      '   AND ${_Live.whereOn('m')} AND $_kTxnLive'
      ' ORDER BY t.occurred_at DESC, t.id DESC',
      <Object?>[startMs, endMs],
    );
  }

  /// Every account's newest balance, one row each.
  ///
  /// One account keeps its own latest balance; `latestBalance()` used to answer
  /// with whichever message spoke last, so a savings account and a credit card
  /// took turns filling the same tile. Grouped by the account the message named,
  /// each keeps its own figure.
  ///
  /// Card limits are deliberately excluded: an available limit is credit, not
  /// money you have, and cards have their own section.
  Future<List<Map<String, Object?>>> latestBalances({int limit = 8}) async {
    // `label` is either the owner's custom name or derived: "Kotak ••1547".
    // The bank is stored per transaction at ingest, and the tail comes from
    // `account`; the pair is assembled here so the one place that draws an
    // account line and the one place that labels it cannot drift apart.
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT t.account, t.balance, t.occurred_at, t.instrument, t.merchant,
             t.bank, t.id AS txn_id
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE t.balance IS NOT NULL
         AND COALESCE(t.instrument, '') <> 'credit_card'
         AND $_kTxnLive
         AND ${_Live.whereOn('m')}
         AND t.id = (
           SELECT t2.id FROM transactions t2
            JOIN messages m2 ON m2.id = t2.message_id
            WHERE COALESCE(t2.account, '') = COALESCE(t.account, '')
              AND t2.balance IS NOT NULL
              AND COALESCE(t2.instrument, '') <> 'credit_card'
              AND COALESCE(t2.excluded, 0) = 0
              AND ${_Live.whereOn('m2')}
            ORDER BY t2.occurred_at DESC, t2.id DESC LIMIT 1
         )
       ORDER BY t.occurred_at DESC
       LIMIT ?
    ''', <Object?>[limit * 3]);
    final Map<String, String> custom = await accountLabels();
    // One row per account identity, not per spelling: "XX1234" and "1234" are
    // the same account. The newest balance wins.
    final Map<String, Map<String, Object?>> unique = <String, Map<String, Object?>>{};
    for (final Map<String, Object?> row in rows) {
      final String key = accountKeyOf(
        bank: row['bank'] as String?,
        tail: row['account'] as String?,
        instrument: row['instrument'] as String?,
      );
      if (unique.containsKey(key)) continue;
      final String fallback =
          accountLabel(bank: row['bank'] as String?, tail: row['account'] as String?);
      unique[key] = <String, Object?>{
        ...row,
        'account_key': key,
        'default_label': fallback,
        'label': (custom[key]?.trim().isNotEmpty ?? false) ? custom[key] : fallback,
      };
      if (unique.length >= limit) break;
    }
    return unique.values.toList(growable: false);
  }

  /// Custom names the owner gave accounts, keyed by [accountKeyOf].
  Future<Map<String, String>> accountLabels() async {
    final List<Map<String, Object?>> rows = await _db.query(
      'account_labels',
      columns: <String>['account_key', 'label'],
    );
    return <String, String>{
      for (final Map<String, Object?> r in rows)
        '${r['account_key']}': '${r['label']}',
    };
  }

  /// Rename an account for display; an empty name restores the derived label.
  Future<void> setAccountLabel(String key, String label) async {
    final String trimmed = label.trim();
    if (trimmed.isEmpty) {
      await _db.delete('account_labels',
          where: 'account_key = ?', whereArgs: <Object?>[key]);
      return;
    }
    await _db.insert(
      'account_labels',
      <String, Object?>{
        'account_key': key,
        'label': trimmed,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: sql.ConflictAlgorithm.replace,
    );
  }

  /// Every message from one sender, oldest first — a conversation.
  ///
  /// The inbox folds a run of rows from the same sender; this is what "open the
  /// conversation" reads. Oldest first because that is how a chat reads, and the
  /// caller decides whether to reverse it.
  ///
  /// Matched on the *conversation key*, not on the raw address. The owner asked
  /// for exactly this: "when the contact is selected it should show all previous
  /// message from the same number". A number is written `+919876543210`,
  /// `919876543210` and `9876543210` by different senders and by the phone's own
  /// providers, and matching on equality showed one of the three spellings — 16
  /// of 31 rows for the busiest number in the owner's corpus.
  ///
  /// The `sender` half of the condition is not redundancy. A row can carry no key:
  /// a restore from a schema-11 backup predates the column, and a caller writing
  /// rows directly never went through ingest. Those rows still belong to the
  /// conversation their own address names, so they are matched by address and the
  /// union is taken. It cannot pull in a stranger's message: the condition is
  /// exactly "this is the address asked for".
  Future<List<Map<String, Object?>>> messagesFromSender(
    String address, {
    int limit = 500,
  }) async {
    // Filtered like every other list: without the live condition, hiding a message
    // then opening its sender's conversation brought it straight back. The inbox
    // said it was gone and one tap said it was not, which is worse than not hiding
    // it at all — the owner cannot tell which screen to believe.
    return _db.rawQuery(
      'SELECT m.*, t.address AS thread_address FROM messages m '
      'LEFT JOIN threads t ON t.id = m.thread_id '
      'WHERE (m.thread_key = ? OR m.sender = ?) AND ${_Live.whereOn('m')} '
      'ORDER BY m.received_at ASC, m.id ASC LIMIT ?',
      <Object?>[senderKey(address), address, limit],
    );
  }

  /// How many live messages this conversation holds, for the "view all" row
  /// in the message detail header.
  Future<int> senderMessageCount(String address) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages m '
      'WHERE (m.thread_key = ? OR m.sender = ?) AND ${_Live.whereOn('m')}',
      <Object?>[senderKey(address), address],
    );
    return ((rows.first['n'] as num?) ?? 0).toInt();
  }

  /// Fill `thread_key` on every message and thread that lacks one.
  ///
  /// Run after a restore, because a backup written by schema 11 has no such
  /// column: its rows arrive with the key NULL, and a conversation would then show
  /// only the messages that came in through ingest. Idempotent — it only touches
  /// NULLs — so it is safe to call on every boot.
  Future<int> backfillThreadKeys() async {
    int touched = 0;
    await _db.transaction<void>((sql.Transaction txn) async {
      final List<Map<String, Object?>> msgs = await txn.query(
        'messages',
        columns: <String>['id', 'sender'],
        where: 'thread_key IS NULL OR thread_key = ?',
        whereArgs: <Object?>[''],
      );
      for (final Map<String, Object?> m in msgs) {
        final String key = senderKey('${m['sender'] ?? ''}');
        if (key.isEmpty) continue;
        await txn.update(
          'messages',
          <String, Object?>{'thread_key': key},
          where: 'id = ?',
          whereArgs: <Object?>[(m['id']! as num).toInt()],
        );
        touched++;
      }
      final List<Map<String, Object?>> threads = await txn.query(
        'threads',
        columns: <String>['id', 'address'],
        where: 'thread_key IS NULL OR thread_key = ?',
        whereArgs: <Object?>[''],
      );
      for (final Map<String, Object?> t in threads) {
        final String key = senderKey('${t['address'] ?? ''}');
        if (key.isEmpty) continue;
        await txn.update(
          'threads',
          <String, Object?>{'thread_key': key},
          where: 'id = ?',
          whereArgs: <Object?>[(t['id']! as num).toInt()],
        );
      }
    });
    return touched;
  }

  /// The parsed money event for one message, if it produced one.
  ///
  /// The inbox row only carries aggregates; the detail screen wants to say
  /// "credit card · upi · ₹99,900 limit left", which needs the row itself.
  // -------------------------------------------------------------------------
  // credit-card cycles
  // -------------------------------------------------------------------------

  /// Find or create the card row, always by (issuer, last4).
  ///
  /// A message that names the issuer but not the card cannot be attributed to a
  /// tail, so it must not mint one. The owner holds two ICICI cards (XX5005 and
  /// XX2000), and every numberless "ICICI Credit card" alert was falling through
  /// to `insert` — because the old reuse rule required the issuer to have
  /// *exactly one* card — minting a row that then collected another card's bills
  /// and payments. One row held ₹97,818.62 of payments against ₹32,975.40 of
  /// debt, printed as −₹64,843.22, and 5005 read ₹18,218.62 unpaid. So:
  ///
  ///  * one card for the issuer → that card, as before;
  ///  * several, and this issuer already has a numberless row → that row, never a
  ///    second one (two numberless rows for one issuer is never right);
  ///  * several and no numberless row → mint exactly one, and only when the
  ///    message carries no tail. The next numberless message reuses it.
  Future<int> ensureCard(CardId card, {sql.DatabaseExecutor? executor}) async {
    final sql.DatabaseExecutor db = executor ?? _db;
    final bool hasTail = card.last4 != null && card.last4!.isNotEmpty;

    final List<Map<String, Object?>> found = await db.query(
      'cards',
      columns: <String>['id'],
      where: 'issuer = ? AND COALESCE(last4, \'\') = ?',
      whereArgs: <Object?>[card.issuer, hasTail ? card.last4 : ''],
      limit: 1,
    );
    if (found.isNotEmpty) return (found.first['id']! as num).toInt();

    // A numberless alert who has now arrived with a tail: adopt it — but only on
    // evidence.
    //
    // `ensureCard` cannot know from a first message that says "towards ICICI Credit
    // Card payment" which card it means, so it mints `icici|null`. When the issuer's
    // confirmation then names `icici|5005`, without adoption the same card exists
    // twice, the two sides of one payment carry different card ids, and the
    // breakdown prints ₹12,000 under a ₹6,000 hero.
    //
    // The old version adopted the *oldest* numberless row for the issuer, which is
    // not evidence of anything: a statement for a brand-new ICICI 9999 renamed an
    // unrelated phantom, dragged a ₹6,000 payment onto a card that was never paid,
    // and left 5005 showing its full ₹20,000 due. Adoption needs something tying
    // the two rows together — the numberless row being the issuer's *only* card, or
    // both rows carrying the same label. Otherwise leave them apart: two cards for
    // one issuer is a situation the owner can see and merge (`_foldInto`), and a
    // wrong guess is not.
    if (hasTail) {
      final List<Map<String, Object?>> numberless = await db.query(
        'cards',
        columns: <String>['id', 'label'],
        where: "issuer = ? AND (last4 IS NULL OR last4 = '')",
        whereArgs: <Object?>[card.issuer],
        orderBy: 'id ASC',
      );
      if (numberless.isNotEmpty) {
        final List<Map<String, Object?>> siblings = await db.query(
          'cards',
          columns: <String>['id'],
          where: 'issuer = ?',
          whereArgs: <Object?>[card.issuer],
        );
        Map<String, Object?>? adopt;
        if (numberless.length == 1 && siblings.length == 1) {
          adopt = numberless.first;
        } else {
          for (final Map<String, Object?> row in numberless) {
            if (card.label != null && row['label'] == card.label) {
              adopt = row;
              break;
            }
          }
        }
        if (adopt != null) {
          final int phantomId = (adopt['id']! as num).toInt();
          await db.update(
            'cards',
            <String, Object?>{
              'last4': card.last4,
              if (card.label != null) 'label': card.label,
            },
            where: 'id = ?',
            whereArgs: <Object?>[phantomId],
          );
          return phantomId;
        }
      }
    }

    // A message that names the issuer but not the card belongs to the card you
    // already have for that issuer — not to a brand new card. Minting one per
    // numberless alert is how four cards became fourteen.
    //
    // The query at the top of this function already answers it: `last4` NULL and
    // `last4` '' both compare equal under COALESCE, so a numberless alert reuses
    // the numberless row whatever spelling created it. Checked before adding a
    // second rule here, and this branch is left as the single-card case it always
    // was: a wider version was written, measured, and found to change nothing, so
    // it is not kept.
    if (!hasTail) {
      final List<Map<String, Object?>> sameIssuer = await db.query(
        'cards',
        columns: <String>['id'],
        where: 'issuer = ?',
        whereArgs: <Object?>[card.issuer],
        orderBy: 'id ASC',
        limit: 2,
      );
      if (sameIssuer.length == 1) {
        return (sameIssuer.first['id']! as num).toInt();
      }
    }

    return db.insert('cards', <String, Object?>{
      'issuer': card.issuer,
      'last4': card.last4,
      'label': card.label,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// Record a bill. One row per (card, cycle) — a second merchant announcing the
  /// same bill updates that row instead of adding another 60,000 of debt.
  ///
  /// Not when the announcement is numberless and the row already holds the bill
  /// of a card we can name. The owner's 2026-11 ICICI bill arrived twice: once as
  /// "credit card 5005, ₹95,818.62" and once as "ICICI Credit card, ₹95,818.62",
  /// and the second overwrote 5005's row on the phantom's row with 2000's
  /// ₹32,975.40 — because the phantom's row already had 2000's bill in the same
  /// cycle and a repeat announcement takes the newer `updated_at`. Two cards'
  /// bills collapsed into one row, so the ₹32,975.40 disappeared from 2000 and
  /// the ₹95,818.62 payment had nothing to clear against.
  Future<bool> upsertCardBill(
    BillNotice bill, {
    int? messageId,
    sql.DatabaseExecutor? executor,
  }) async {
    final String? cycle = bill.cycleKey;
    if (cycle == null) return false;
    final sql.DatabaseExecutor db = executor ?? _db;
    final int cardId = await ensureCard(bill.card, executor: db);
    final int now = DateTime.now().millisecondsSinceEpoch;

    // Whether the row this bill landed on is a card we can name. A numberless
    // announcement is weaker evidence than a named one, so it never replaces it.
    final bool namedCard = await _cardHasTail(db, cardId);

    // A numberless announcement that repeats a named card's bill is that bill,
    // already recorded.
    //
    // The owner's 2026-11 statement arrived as "credit card 5005 ₹95,818.62" and
    // as "ICICI Credit card ₹95,818.62", and 2000's arrived as "ICICI Credit card
    // ₹32,975.40" and as "credit card 2000 ₹32,975.40". Writing the numberless
    // copy on a card we cannot name is how one bill became two debts of the same
    // size — and, on the same row, how one card's payments came to be charged
    // against another card's bill.
    if (!namedCard) {
      final List<Map<String, Object?>> twin = await db.rawQuery(
        '''
        SELECT 1 FROM card_bills b JOIN cards c ON c.id = b.card_id
         WHERE c.issuer = ? AND COALESCE(c.last4, '') <> ''
           AND b.cycle_key = ? AND ABS(b.due_amount - ?) < 0.005
         LIMIT 1
      ''',
        <Object?>[bill.card.issuer, cycle, bill.dueAmount],
      );
      if (twin.isNotEmpty) return false;
    }

    final List<Map<String, Object?>> existing = await db.query(
      'card_bills',
      columns: <String>['id', 'due_amount', 'message_id'],
      where: 'card_id = ? AND cycle_key = ?',
      whereArgs: <Object?>[cardId, cycle],
      limit: 1,
    );

    // Learn the cycle day from the due date. Cards bill on a fixed day of the
    // month, so one observed date lets the next cycle be projected even if no
    // message arrives for it.
    if (bill.dueAt != null) {
      await db.update(
        'cards',
        <String, Object?>{
          'cycle_day': DateTime.fromMillisecondsSinceEpoch(bill.dueAt!).day,
        },
        where: 'id = ?',
        whereArgs: <Object?>[cardId],
      );
    }

    if (existing.isEmpty) {
      await db.insert('card_bills', <String, Object?>{
        'card_id': cardId,
        'cycle_key': cycle,
        'due_amount': bill.dueAmount,
        'minimum_due': bill.minimumDue,
        'due_at': bill.dueAt,
        'statement_at': now,
        'message_id': messageId,
        'updated_at': now,
      });
      return true;
    }

    // A repeat announcement is not new debt. Only a *different* figure is worth
    // writing, and that is a correction to the same bill, not an addition.
    final double was = ((existing.first['due_amount'] as num?) ?? 0).toDouble();
    if (was == bill.dueAmount && bill.dueAt == null) return false;

    // A numberless announcement never overwrites a named card's bill, and never
    // has its own overwritten by the noise it attracted. Both directions matter:
    // the phantom row's 2026-11 row was first 2000's ₹32,975.40 and then the
    // numberless ₹95,818.62 restatement, so the 2000 bill vanished from 2000 and
    // the 5005 payment had no ₹95,818.62 to clear.
    if (!namedCard) {
      final int? incumbentMessage = (existing.first['message_id'] as num?)
          ?.toInt();
      if (!await _messageNamesNoCard(db, incumbentMessage)) {
        // The row belongs to a named card's bill; a numberless echo is not its
        // correction.
        return false;
      }
    }

    await db.update(
      'card_bills',
      <String, Object?>{
        'due_amount': bill.dueAmount,
        if (bill.minimumDue != null) 'minimum_due': bill.minimumDue,
        if (bill.dueAt != null) 'due_at': bill.dueAt,
        // Keep the message that last set the figure. It is what `_applyV13` reads
        // to decide whether a row's amount is a named card's bill or a guess.
        'message_id': messageId,
        'updated_at': now,
      },
      where: 'card_id = ? AND cycle_key = ?',
      whereArgs: <Object?>[cardId, cycle],
    );
    return was != bill.dueAmount;
  }

  /// Whether this card row carries a tail we can name.
  static Future<bool> _cardHasTail(sql.DatabaseExecutor db, int cardId) async {
    final List<Map<String, Object?>> rows = await db.query(
      'cards',
      columns: <String>['last4'],
      where: 'id = ?',
      whereArgs: <Object?>[cardId],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    final String tail = '${rows.first['last4'] ?? ''}';
    return tail.isNotEmpty;
  }

  /// Whether the message that wrote a bill named no card.
  ///
  /// A null message (a row written before bills recorded one) counts as
  /// numberless: there is no evidence in text, only the row it sits on.
  static Future<bool> _messageNamesNoCard(
    sql.DatabaseExecutor db,
    int? messageId,
  ) async {
    if (messageId == null) return true;
    final List<Map<String, Object?>> rows = await db.query(
      'messages',
      columns: <String>['body'],
      where: 'id = ?',
      whereArgs: <Object?>[messageId],
      limit: 1,
    );
    if (rows.isEmpty) return true;
    final CardId? seen = cardOf('${rows.first['body'] ?? ''}');
    return seen == null || seen.last4 == null || seen.last4!.isEmpty;
  }

  /// Record a repayment, reporting *why* it did or did not write a row.
  ///
  /// A restatement is folded by [balanceAfter], not by the day: two genuine payments
  /// of the same amount on different days leave a *different* account balance, while
  /// the same debit announced twice (a bank re-sending an alert, a daily digest)
  /// repeats the same balance to the rupee.
  ///
  /// The return value is an outcome rather than a bool because `ingest` has already
  /// written this message's `transactions` row and must know whether that row's
  /// money is already counted. Treating every non-write the same way made the answer
  /// depend on arrival order: the card issuer's confirmation landing before the
  /// bank's debit folded the debit, zeroed its cash, and the month lost ₹6,000.
  Future<(CardPaymentOutcome, int)> recordCardPayment(
    PaymentNotice payment, {
    required int paidAt,
    int? messageId,
    double? balanceAfter,
    String? balanceAccount,
    bool? movesCash,
    sql.DatabaseExecutor? executor,
  }) async {
    final sql.DatabaseExecutor db = executor ?? _db;
    final int cardId = await ensureCard(payment.card, executor: db);
    // The cycle the money belongs to is the bill it pays, not the month the
    // money left. Paying a December bill on 2 January used to file the payment
    // under January, so the December bill never cleared and the card kept
    // showing a debt that had already been settled.
    final String cycle = await _paymentCycleFor(db, cardId, paidAt);

    // The key is built from the card *row* this payment resolved to, not from the
    // card as the message named it.
    //
    // `ensureCard` deliberately folds a numberless "towards ICICI Credit Card
    // payment" onto the one ICICI card the owner already has, which is right — but
    // the two messages then carried keys `icici|null|...` and `icici|5005|...`, so
    // the card row was shared while the dedupe key was not. The passbook counted
    // the same 6,000 twice: `card_payments` 12,000 against a 6,000 debit. Using the
    // resolved card id as the identity is what makes "one payment seen from both
    // sides" actually one row.
    //
    // The day is gone from the key on purpose. Two genuine ₹10,000 payments on one
    // bill, same day, are an ordinary event; a key of card+amount+day gave them the
    // same `dedupe_key`, so the fold accepted both and the UNIQUE constraint threw —
    // and because `ingestMany` is one transaction, that threw away the whole sweep,
    // OTPs included. The key now identifies one message's row (its own instant and
    // message id), and the fold above — not the key — decides whether two messages
    // describe one movement. A key that can only ever collide with the row it is
    // replacing cannot reject a row the fold accepted.
    final String key = paymentKeyOf(cardId, payment.amount, paidAt, messageId);

    // A payment recorded by hand has no message, so there is no cash flag to read;
    // it is money that left regardless. A message-backed call takes the flag from
    // its own `transactions` row, which is false exactly for the issuer's
    // confirmation. `_ownPaymentCash` decides what that flag is worth once it knows
    // whether the other side of the movement is already counted.
    final bool accountSide = movesCash ?? (balanceAfter != null);

    // An echo cannot name an account. The bank's debit names "A/c XX4321"; the
    // issuer's confirmation names the *card* — and a digest that repeats the account's
    // running balance still attributes it to "ICICI Credit Card XX5005". Treating that
    // tail as an account number makes one movement look like two positions, which is
    // how a bank's own re-send of a ₹6,000 payment became a second ₹6,000 on the hero.
    final String? balanceAccountName = accountSide ? balanceAccount : null;

    // One movement, seen twice, is recognised by the running balance, not by a
    // clock.
    //
    // The balance is the only fact that distinguishes the two cases honestly: a
    // bank re-sending an alert repeats the same balance to the rupee however long
    // it waits, and two real payments leave different balances however close
    // together. A six-hour window here was an invention, and it split one payment
    // announced at 23:50 and confirmed at 07:00 into two.
    //
    // The balance read here is the one stored on the *payment row*, not the one on
    // whichever message created it. The issuer's confirmation prints no balance, so
    // when it arrived first the row used to carry none and every later debit of the
    // same amount folded into it for the next 24 hours, whatever its balance. That
    // is the ordinary morning order — the issuer's batch at 08:00, the bank's debit
    // in the afternoon — so a real ₹6,000 disappeared on a normal day. The evidence
    // has to outlive the row's first message.
    final List<Map<String, Object?>> candidates = await db.rawQuery(
      'SELECT p.id AS id, p.paid_at AS paid_at, p.cycle_key AS cycle_key,'
      '       p.cash_at AS cash_at, p.cash_message_id AS cash_message_id,'
      '       p.message_id AS message_id,'
      '       COALESCE(p.balance, t.balance) AS printed_balance,'
      '       COALESCE(p.balance_account, t.account) AS account,'
      '       t.cash_flow AS message_cash'
      '  FROM card_payments p'
      '  LEFT JOIN transactions t ON t.message_id = p.message_id'
      ' WHERE p.card_id = ? AND ABS(p.amount - ?) < 0.005'
      ' ORDER BY ABS(p.paid_at - ?) ASC, p.id DESC',
      <Object?>[cardId, payment.amount, paidAt],
    );

    // Which movement is this message a sighting of?
    //
    // A payment's identity is the **account and the balance together**, never the
    // balance alone. Two accounts can print the same round number after a payment —
    // a salary account and a savings account both reading 44,000 is ordinary — and
    // treating that as one position folded two real payments into one row: 12,000
    // left the owner's banks and the screen said 6,000. One account repeating a
    // position is one movement; two accounts are two, whatever they read.
    //
    // The second half is that a matching position on *any* row at this amount is a
    // sighting of that row, not only on the nearest one. A bank that re-sends an
    // alert after another payment of the same amount is announcing the earlier
    // movement again; comparing only against the nearest row counted a phantom
    // third payment and inflated both the hero and the tile.
    //
    // Everything below reads `printed_balance`, which is the best number ever
    // printed for that row on either side ([_absorbPaymentEvidence] stores it), so a
    // confirmation arriving first no longer hides the debit's evidence from the next
    // arrival.
    final double eps = 0.005;
    bool sameMoney(double a, double b) => (a - b).abs() <= eps;

    // The account a sighting names. Only a message that moved cash names a *bank*
    // account; a card-side message carries the card's tail ("XX5005") in the same
    // column, so reading it as an account is what split one movement in two.
    String? sampleAccount(Map<String, Object?> row) =>
        (row['message_cash'] as num?) == 1 ? row['account'] as String? : null;

    // Two sides that both name an account and differ are two positions, always.
    // When either side is silent (a card-side echo, or an alert that prints no
    // account) the balance has to decide, which is the pre-existing case.
    bool sameAccountAs(Map<String, Object?> row) {
      final String? rowAccount = sampleAccount(row);
      if (rowAccount == null || balanceAccountName == null) return true;
      return rowAccount == balanceAccountName;
    }

    // 1. The same position on the same account: this message is that movement said
    //    again — unless money came back in between, which makes the repeat prove
    //    nothing and the movement real a second time.
    if (balanceAfter != null) {
      for (final Map<String, Object?> row in candidates) {
        final double? was = (row['printed_balance'] as num?)?.toDouble();
        if (was == null || !sameMoney(was, balanceAfter)) continue;
        if (!sameAccountAs(row)) continue;
        // A credit of at least the payment's own amount landing between the two is
        // money that restored the balance, and the repeat then proves nothing — a
        // ₹50 refund does not qualify, which is what keeps this from splitting one
        // payment into two.
        final bool restored = await _creditRestoredBalance(
          db,
          from: (row['paid_at']! as num).toInt(),
          to: paidAt,
          atLeast: payment.amount,
          account: sampleAccount(row),
          currentAccount: balanceAccountName,
        );
        if (restored) continue;
        return _absorbPaymentEvidence(
          db,
          rowId: (row['id']! as num).toInt(),
          cardId: cardId,
          outcome: CardPaymentOutcome.duplicate,
          balance: balanceAfter,
          balanceAccount: balanceAccount,
          accountSide: accountSide,
          paidAt: paidAt,
          messageId: messageId,
        );
      }

      // 2. A *different* position that the movements in between fully explain is
      //    still the same movement. A ₹500 coffee between a ₹6,000 debit and the
      //    bank's digest of it moves the balance to 43,500; the digest is that
      //    payment, not a second one.
      //
      //    The arithmetic is done once, as a prefix sum over the account's own
      //    movements, and every candidate is answered by two lookups. Asking the
      //    database per candidate made an ordinary month quadratic: 450 payments at
      //    one amount meant 200,000 queries inside a sweep and the app's own test
      //    timed out. Card payments are left out of the sum entirely — they are
      //    sightings of the movements being judged, and counting one would let a
      //    second real payment explain its own ₹6,000 away.
      final _AccountWalk? walk = await _accountWalk(db, candidates, to: paidAt);
      if (walk != null) {
        for (final Map<String, Object?> row in candidates) {
          final double? was = (row['printed_balance'] as num?)?.toDouble();
          if (was == null) continue;
          if (!sameAccountAs(row)) continue;
          final double? expected = walk.balanceAt(
            from: (row['paid_at']! as num).toInt(),
            to: paidAt,
            was: was,
          );
          if (expected == null || !sameMoney(expected, balanceAfter)) continue;
          // ₹6,000 that came back is ₹6,000 that went out again, whether or not the
          // refund named the account it landed in — "credited to your account" names
          // none. Without this the replay concludes nothing else moved and folds a
          // second real payment into the first.
          final bool restored = await _creditRestoredBalance(
            db,
            from: (row['paid_at']! as num).toInt(),
            to: paidAt,
            atLeast: payment.amount,
            account: sampleAccount(row),
            currentAccount: balanceAccountName,
          );
          if (restored) continue;
          return _absorbPaymentEvidence(
            db,
            rowId: (row['id']! as num).toInt(),
            cardId: cardId,
            outcome: CardPaymentOutcome.duplicate,
            balance: balanceAfter,
            balanceAccount: balanceAccount,
            accountSide: accountSide,
            paidAt: paidAt,
            messageId: messageId,
          );
        }
      }
    }

    if (balanceAfter == null) {
      // 3. Nothing was printed to compare, so the movement has to be recognised by what
      //    it is rather than by when it arrived. Three cases, and a clock decides none
      //    of them where evidence exists.
      if (accountSide) {
        // 3a. This message moved money but printed no balance: a real debit from a bank
        //     that does not print "Avl Bal". If an echo of this amount is already on the
        //     card, this is that movement's first account-side sighting — the ordinary
        //     "issuer's batch at 08:00, debit in the afternoon" order, which may be an
        //     afternoon three days later. Folding here is what gives the row the cash and
        //     the instant the tile and the hero both window, and it is the same evidence
        //     rule as 3b: same amount, same card, close enough to be one movement.
        final Map<String, Object?>? echo = _echoAtAmount(
          candidates,
          paidAt: paidAt,
          windowMs: await _paymentMatchWindowMs(db, cardId: cardId),
        );
        if (echo != null) {
          return _absorbPaymentEvidence(
            db,
            rowId: (echo['id']! as num).toInt(),
            cardId: cardId,
            outcome: CardPaymentOutcome.duplicate,
            balance: balanceAfter,
            balanceAccount: balanceAccount,
            accountSide: accountSide,
            paidAt: paidAt,
            messageId: messageId,
          );
        }
      }
      if (!accountSide) {
        // 3b. An echo is never its own movement, however late it arrives.
        //
        //     This is the round-seven defect. Round six decided a balance-less sighting
        //     inside 24 hours of a row belonged to it and outside 24 hours did not, so a
        //     bank that debited on Friday and whose issuer confirmed on Monday left a
        //     permanent orphan: ₹6,000 left the account, the hero said −6,000, the tile
        //     said 12,000 and the card's due was understated by ₹6,000 — and with three
        //     such payments the card claimed the bank owed the owner money. A weekend is
        //     not evidence of a second payment, and neither is 25 hours. What makes a
        //     confirmation and a debit one movement is that they are the same amount on
        //     the same card, close enough together that they cannot be two, and that
        //     nothing in the account's own movements explains a second one having
        //     happened. The statement each was filed under is deliberately not consulted:
        //     it is assigned by the nearest due date, so it can differ by twenty minutes
        //     and split one payment in two (see [_echoTarget]).
        final Map<String, Object?>? target = _echoTarget(
          candidates,
          paidAt: paidAt,
          windowMs: await _paymentMatchWindowMs(db, cardId: cardId),
        );
        if (target != null) {
          final bool restored = await _creditRestoredBalance(
            db,
            from: (target['paid_at']! as num).toInt(),
            to: paidAt,
            atLeast: payment.amount,
            account: sampleAccount(target),
            currentAccount: balanceAccountName,
          );
          if (!restored) {
            return _absorbPaymentEvidence(
              db,
              rowId: (target['id']! as num).toInt(),
              cardId: cardId,
              outcome: CardPaymentOutcome.restated,
              balance: balanceAfter,
              balanceAccount: balanceAccount,
              accountSide: accountSide,
              paidAt: paidAt,
              messageId: messageId,
            );
          }
        }
        // No movement at this amount to confirm. It becomes its own row, and because no
        // account moved for it the row owns no cash: the tile and the card's paid total
        // leave it out ([_kPaymentOwnsCash]) rather than counting a number the bank
        // never moved. A later real debit at this amount then folds into it — case 3a.
      } else {
        // 3c. Two sightings that both moved money, neither printing a balance. There is
        //     nothing to compare and no echo between them, so this is the documented
        //     24-hour fallback: inside it, a bank re-sending an alert; outside it, a
        //     second real payment, because losing one is the worse error. This is not
        //     the identity rule — it is the last resort of an alert with no numbers in
        //     it at all, and it is pinned as such.
        for (final Map<String, Object?> row in candidates) {
          final int otherAt = (row['paid_at']! as num).toInt();
          if (otherAt > paidAt
              ? otherAt - paidAt >= _kPaymentFallbackWindowMs
              : paidAt - otherAt >= _kPaymentFallbackWindowMs) {
            continue;
          }
          // A salary or refund landing in between restores the balance, so the second
          // real payment is not a restatement. The credit is matched on the account
          // when both print one, and accepted when either does not name one — a
          // "credited to your account" alert is still a credit.
          final bool restored = await _creditRestoredBalance(
            db,
            from: otherAt,
            to: paidAt,
            atLeast: 0,
            account: sampleAccount(row),
            currentAccount: balanceAccountName,
          );
          if (restored) continue;
          return _absorbPaymentEvidence(
            db,
            rowId: (row['id']! as num).toInt(),
            cardId: cardId,
            outcome: CardPaymentOutcome.restated,
            balance: balanceAfter,
            balanceAccount: balanceAccount,
            accountSide: accountSide,
            paidAt: paidAt,
            messageId: messageId,
          );
        }
      }
    } else if (candidates.isNotEmpty &&
        candidates.every(
          (Map<String, Object?> r) => r['printed_balance'] == null,
        )) {
      // 4. Every sighting so far is an echo with no number — the issuer's batch
      //    landed first. This debit is that movement's first account-side sighting,
      //    so it folds in and leaves its balance behind for the next one to be
      //    judged against. This is the ordinary morning order and the reason the
      //    evidence lives on the row rather than on the message that arrived first.
      //
      //    Bounded like every other fold ([_paymentMatchWindowMs]): on a card whose
      //    statements never arrive as SMS there is no other test at all, so without
      //    this an "echo" a quarter ago swallowed a real payment — two ₹6,000
      //    payments ninety days apart became one row and the card read ₹6,000 paid
      //    where ₹12,000 had left the account.
      final int windowMs = await _paymentMatchWindowMs(db, cardId: cardId);
      Map<String, Object?>? waiting;
      for (final Map<String, Object?> row in candidates) {
        if ((paidAt - (row['paid_at']! as num).toInt()).abs() > windowMs) {
          continue;
        }
        waiting = row;
        break;
      }
      if (waiting != null) {
        return _absorbPaymentEvidence(
          db,
          rowId: (waiting['id']! as num).toInt(),
          cardId: cardId,
          outcome: CardPaymentOutcome.duplicate,
          balance: balanceAfter,
          balanceAccount: balanceAccount,
          accountSide: accountSide,
          paidAt: paidAt,
          messageId: messageId,
        );
      }
    }

    // Nothing matched: a balance that this account did not hold, or one no sighting
    // could explain. That is a real second movement.

    final int rowId = await db.insert('card_payments', <String, Object?>{
      'card_id': cardId,
      'cycle_key': cycle,
      'amount': payment.amount,
      'paid_at': paidAt,
      'source': payment.source,
      'dedupe_key': key,
      'message_id': messageId,
      'balance': balanceAfter,
      'balance_account': balanceAccount,
      // Filled in below: which message's own row counts this movement's money, and
      // when it moved. One payment, one cash row, wherever it was first seen.
      'cash_at': paidAt,
      'cash_message_id': null,
      // The movement this row belongs to, written once and kept when the other
      // side of the movement folds in. Readers trust this decision instead of
      // guessing identity from an amount and a window ([_kPaymentOwnsCash]).
      'movement_id': 'mv_${cardId}_${paidAt}_${messageId ?? 'manual'}',
    });
    await _ownPaymentCash(
      db,
      rowId: rowId,
      messageId: messageId,
      cashAt: paidAt,
      accountSide: accountSide,
    );
    return (CardPaymentOutcome.recorded, cardId);
  }

  /// Fold this message into [rowId], keeping the best evidence either side had.
  ///
  /// The row is the movement; the messages are sightings of it. Whichever sighting
  /// printed a balance, the row keeps it — so a confirmation arriving before the
  /// bank's debit does not erase the debit's evidence — and the row remembers when
  /// the cash actually moved.
  Future<(CardPaymentOutcome, int)> _absorbPaymentEvidence(
    sql.DatabaseExecutor db, {
    required int rowId,
    required int cardId,
    required CardPaymentOutcome outcome,
    required double? balance,
    required String? balanceAccount,
    required bool accountSide,
    required int paidAt,
    required int? messageId,
  }) async {
    final Map<String, Object?> values = <String, Object?>{};
    if (balance != null) {
      // The row's own number is what decides every later message at this amount, so
      // the *account-side* balance is the one the row keeps. A card-side echo that
      // repeats a running total (a digest quoting "Avl Bal 43,500" under the card's
      // name) must not overwrite the number the money actually left with, or the next
      // real payment is judged against a figure no account ever held.
      //
      // A row created by an echo has no number yet, so the echo's is better than
      // nothing and is stored; the account's own sighting replaces it when it lands.
      final bool keepOwnerNumber = accountSide;
      if (keepOwnerNumber ||
          !(await _hasAccountSidedBalance(db, rowId: rowId))) {
        values['balance'] = balance;
        if (balanceAccount != null && accountSide) {
          values['balance_account'] = balanceAccount;
        }
      }
    }
    if (values.isNotEmpty) {
      await db.update(
        'card_payments',
        values,
        where: 'id = ?',
        whereArgs: <Object?>[rowId],
      );
    }
    await _ownPaymentCash(
      db,
      rowId: rowId,
      messageId: messageId,
      cashAt: paidAt,
      accountSide: accountSide,
    );
    return (outcome, cardId);
  }

  /// Which existing movement a balance-less, cash-less sighting is confirming.
  ///
  /// A card-side confirmation prints the card's books, never a bank balance, so it
  /// can never be compared by position. What it does carry is everything else that
  /// identifies the movement: the amount and the card.
  ///
  /// Three tests:
  ///
  /// 1. The candidate must **own cash**. Two confirmations of the same amount with no
  ///    bank alert between them are two sightings of two movements (the app cannot
  ///    tell, and losing a payment is the worse error), so an echo never folds onto a
  ///    row that is itself an echo. A row recorded by hand owns its cash by
  ///    construction — there is no message that could own it instead — which is the same
  ///    reading `_kPaymentOwnsCash` gives it.
  /// 2. The two instants must be close enough to be one movement
  ///    ([_paymentMatchWindowMs]): an issuer confirms within hours or days, never after
  ///    the card's next statement has already fallen due.
  /// 3. Nothing in the account's own movements may explain a second payment; that is
  ///    the caller's [_creditRestoredBalance] question, asked once a candidate is
  ///    chosen.
  ///
  /// **`cycle_key` is not one of them.** The statement a payment is filed under is
  /// assigned per message by [_paymentCycleFor], which picks the nearest due date — so
  /// two sightings minutes apart can be filed under two different statements and a
  /// comparison of the keys splits one movement in two. That is exactly what happened:
  /// a debit at 23:50 and its confirmation at 00:10, twenty minutes straddling the
  /// midpoint between two bills, produced two rows, a ₹12,000 tile under a −₹6,000 hero
  /// and a card due ₹6,000 low. Which bill a payment paid is a billing-attribution
  /// question; whether two messages are one payment is not, and the answer to the
  /// second may never depend on the first.
  ///
  /// [candidates] arrives nearest-first, so the first row that passes is the nearest
  /// one, and returning it only decides which row keeps the evidence. The money is one
  /// movement whichever row it is.
  static Map<String, Object?>? _echoTarget(
    List<Map<String, Object?>> candidates, {
    required int paidAt,
    required int windowMs,
  }) {
    for (final Map<String, Object?> row in candidates) {
      if (row['cash_message_id'] == null && row['message_id'] != null) continue;
      if ((paidAt - (row['paid_at']! as num).toInt()).abs() > windowMs) {
        continue;
      }
      return row;
    }
    return null;
  }

  /// The cash-less sighting of this amount already on the card, waiting for a debit.
  ///
  /// The mirror of [_echoTarget]: a real debit that printed no balance is the movement's
  /// *account side*, and if the issuer already confirmed it there is a row waiting for
  /// that sighting. Same three tests, and the same refusal to let `cycle_key` decide —
  /// the balance-less straddle split exactly the same way. The row must **not** already
  /// own cash, or it has had its debit and this one is a second payment.
  static Map<String, Object?>? _echoAtAmount(
    List<Map<String, Object?>> candidates, {
    required int paidAt,
    required int windowMs,
  }) {
    for (final Map<String, Object?> row in candidates) {
      if (row['cash_message_id'] != null) continue;
      if ((paidAt - (row['paid_at']! as num).toInt()).abs() > windowMs) {
        continue;
      }
      return row;
    }
    return null;
  }

  /// How far apart two sightings of one card payment may be and still be one movement.
  ///
  /// Identity is the amount, the card and the cash owner; this is a plausibility bound,
  /// and its unit is the card's **own billing period** rather than an invented number of
  /// hours. An issuer confirms a payment within hours or days; a message that says
  /// "payment received" after the following statement has already fallen due is not a late
  /// confirmation, it is a sighting of a different payment.
  ///
  /// The number itself is [_kCardPeriodMs], which is also what [_kPaymentOwnsCash] reads.
  /// That is deliberate: the writer's fold and the reader's duplicate test used to compute
  /// identity from two different quantities, and the ₹12,000 tile under a −₹6,000 hero was
  /// the gap between them. One expression, one answer.
  ///
  /// Round eight's version of this function started at 31 days and only ever lowered it, so
  /// its documented 62-day ceiling was dead and a quarterly card's genuine 45-day-late
  /// confirmation split in two. It now reads the modal gap between statements and clamps
  /// honestly at [_kMinCardPeriodMs] (a week) at the bottom and 62 days at the top, and
  /// returns [_kDefaultCardPeriodMs] (62 days) when the card has no usable gap to take a mode
  /// from — see [_kCardPeriodMs] for why a too-wide window is the safe side of this trade.
  /// The floor is a week and not a day: two statements a minute apart are a parse artefact (a
  /// bank revising a due date), not a billing period.
  static Future<int> _paymentMatchWindowMs(
    sql.DatabaseExecutor db, {
    required int cardId,
  }) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT ${_kCardPeriodMs('?')} AS periodMs',
      <Object?>[cardId],
    );
    return (rows.first['periodMs'] as num?)?.toInt() ?? _kDefaultCardPeriodMs;
  }

  /// Does this row already carry a balance that came from the account side?
  ///
  /// An echo's number is a hypothesis; the account's own is evidence. Once the
  /// evidence is in, a later echo repeating a running total must not overwrite it.
  Future<bool> _hasAccountSidedBalance(
    sql.DatabaseExecutor db, {
    required int rowId,
  }) async {
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT p.balance AS balance, p.balance_account AS balance_account, '
      '       p.cash_message_id AS cash_message_id '
      '  FROM card_payments p WHERE p.id = ? LIMIT 1',
      <Object?>[rowId],
    );
    if (rows.isEmpty) return false;
    final Map<String, Object?> row = rows.first;
    return row['balance'] != null && row['balance_account'] != null;
  }

  /// Record one movement's cash on exactly one message's `transactions` row.
  ///
  /// A card payment is one movement of money seen from up to two sides: the bank
  /// reporting the debit and the issuer confirming receipt. Both messages carry a
  /// `transactions` row, and `cash_net` sums that table — so counting both is how one
  /// ₹6,000 payment became ₹12,000 on the hero.
  ///
  /// The account side owns the money: a message that printed a balance is proof money
  /// left an account, and its own instant is when it moved. A card-side confirmation
  /// never owns it, even alone — `isCashFlow` already calls a card-side message
  /// non-cash, and that rule is older than this fold and pinned by
  /// `money_data_test.dart`.
  ///
  /// The first account-side sighting takes ownership; a later one is the same
  /// movement announced again (a re-sent alert, a digest), so its own row is cleared
  /// and its time does not overwrite the first. That is what makes the hero count one
  /// payment once, however many times the bank says it, and gives the tile a single
  /// instant to window on.
  Future<void> _ownPaymentCash(
    sql.DatabaseExecutor db, {
    required int rowId,
    required int? messageId,
    required int cashAt,
    required bool accountSide,
  }) async {
    if (messageId == null) {
      // Recorded by hand: no message, no transaction row, and no second sighting.
      // The row's own `cash_at` is all the tile has to window on.
      await db.update(
        'card_payments',
        <String, Object?>{'cash_at': cashAt},
        where: 'id = ?',
        whereArgs: <Object?>[rowId],
      );
      return;
    }

    if (!accountSide) {
      // A card-side sighting is an echo: the issuer booked the payment, no account
      // moved. Its row must not move the hero, and its time is not the cash time —
      // a bank side arriving later sets that.
      await db.update(
        'transactions',
        <String, Object?>{'cash_flow': 0},
        where: 'message_id = ? AND kind = ?',
        whereArgs: <Object?>[messageId, 'card_payment'],
      );
      return;
    }

    final List<Map<String, Object?>> rows = await db.query(
      'card_payments',
      columns: <String>['cash_message_id'],
      where: 'id = ?',
      whereArgs: <Object?>[rowId],
      limit: 1,
    );
    final int? owner = rows.isEmpty
        ? null
        : (rows.first['cash_message_id'] as num?)?.toInt();

    if (owner != null && owner != messageId) {
      // The money is already counted on the first account-side sighting. This one is
      // the same movement said again, so it must not count a second time.
      await db.update(
        'transactions',
        <String, Object?>{'cash_flow': 0},
        where: 'message_id = ? AND kind = ?',
        whereArgs: <Object?>[messageId, 'card_payment'],
      );
      return;
    }

    await db.update(
      'card_payments',
      <String, Object?>{
        'cash_message_id': messageId,
        // The bank's own instant. Before this, the row carried the confirmation's
        // time, and a movement confirmed at 08:00 and debited at 14:00 sat outside a
        // window the hero counted it inside.
        'cash_at': cashAt,
      },
      where: 'id = ?',
      whereArgs: <Object?>[rowId],
    );
    await db.update(
      'transactions',
      <String, Object?>{'cash_flow': 1},
      where: 'message_id = ? AND kind = ?',
      whereArgs: <Object?>[messageId, 'card_payment'],
    );
  }

  /// The account's own movements over a window, as a running total per instant.
  ///
  /// [balanceAt] answers "what should this account read at time T, given it read
  /// [was] at some earlier instant", by adding the movements in between. It is one
  /// query and two binary searches, not a query per candidate: asking the database
  /// per candidate made an ordinary month quadratic — 450 payments at one amount
  /// meant 200,000 queries inside a sweep and the app's own test timed out.
  ///
  /// Card payments are excluded. They are sightings of the movements being judged,
  /// and counting one would let a second real payment explain its own ₹6,000 away
  /// and collapse two movements into one.
  Future<_AccountWalk?> _accountWalk(
    sql.DatabaseExecutor db,
    List<Map<String, Object?>> candidates, {
    required int to,
  }) async {
    String? account;
    int lo = to;
    for (final Map<String, Object?> row in candidates) {
      final int at = (row['paid_at']! as num).toInt();
      if (at < lo) lo = at;
      if (account == null && (row['message_cash'] as num?) == 1) {
        account = row['account'] as String?;
      }
    }
    if (account == null) return null;

    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT t.occurred_at AS at, t.direction AS direction, t.amount AS amount '
      '  FROM transactions t JOIN messages m ON m.id = t.message_id '
      ' WHERE t.account = ? AND t.occurred_at >= ? AND t.occurred_at <= ? '
      '   AND t.kind <> ? AND ${_Live.whereOn('m')} AND $_kTxnLive '
      ' ORDER BY t.occurred_at ASC, t.id ASC',
      <Object?>[
        account,
        lo - _kPaymentFallbackWindowMs,
        to + _kPaymentFallbackWindowMs,
        'card_payment',
      ],
    );
    final List<int> at = <int>[];
    final List<double> running = <double>[];
    double total = 0;
    for (final Map<String, Object?> row in rows) {
      final double amount = (row['amount'] as num?)?.toDouble() ?? 0;
      total += row['direction'] == 'credit' ? amount : -amount;
      at.add((row['at']! as num).toInt());
      running.add(total);
    }
    return _AccountWalk(at, running);
  }

  /// Did a credit land between two payment messages, large enough to have put the
  /// balance back?
  ///
  /// This is the one question the balance alone cannot answer: ₹6,000 out, ₹6,000
  /// in, ₹6,000 out leaves the same balance twice and looks exactly like one
  /// payment announced twice. [atLeast] is the bar for "put it back": the payment's
  /// own amount when both messages print a balance (a small refund is not a
  /// restoration), and zero when a balance is missing and any credit is worth
  /// knowing about.
  Future<bool> _creditRestoredBalance(
    sql.DatabaseExecutor db, {
    required int from,
    required int to,
    required double atLeast,
    required String? account,
    required String? currentAccount,
  }) async {
    final int lo = from < to ? from : to;
    final int hi = from < to ? to : from;
    final List<Map<String, Object?>> rows = await db.rawQuery(
      'SELECT 1 FROM transactions c JOIN messages mc ON mc.id = c.message_id '
      ' WHERE c.direction = ? AND c.occurred_at > ? AND c.occurred_at < ? '
      '   AND c.amount >= ? AND mc.deleted = 0 AND mc.blocked = 0 '
      '   AND (c.account IS NULL OR ? IS NULL OR ? IS NULL '
      '        OR c.account = ? OR c.account = ?) '
      ' LIMIT 1',
      <Object?>[
        'credit',
        lo,
        hi,
        atLeast,
        account,
        currentAccount,
        account,
        currentAccount,
      ],
    );
    return rows.isNotEmpty;
  }

  /// Every card with its current cycle: what is owed, what has been paid, when.
  ///
  /// A bill or a repayment whose SMS the user hid is left out of the arithmetic.
  /// The rows stay (a re-sync must not resurrect the message and then double-count
  /// the bill), but a hidden statement is not a debt the owner is being shown —
  /// the whole point of hiding it is that it was wrong.
  ///
  /// A card with nothing left to show is dropped from the list rather than drawn as
  /// an empty tile: once its only bill is hidden there is no card to talk about,
  /// and the tile would invite a tap into a detail page with nothing behind it.
  /// The `cards` row itself stays, so re-ingesting the message finds it again.
  ///
  /// **A row with no number is not a card the owner holds.** Three survived the
  /// repairs — `icici|null`, `slice|null`, `rbl|null` — and on a screenshot the
  /// ICICI one reads as a fourth ICICI card beside the two real ones. Its debt is
  /// not shown here either: every bill it still holds has been proven to be a
  /// stated card's own (see `_dropEchoBills`), and a repayment nobody can place is
  /// not a figure to lead a tile with. The money is still recorded and still opens
  /// from its statement; what it is not is a card.
  Future<List<Map<String, Object?>>> cardCycles() async {
    return _db.rawQuery('''
      SELECT c.id, c.issuer, c.last4, c.label, c.cycle_day,
             c.total_limit, c.outstanding AS card_outstanding, c.limits_at,
             b.cycle_key, b.due_amount, b.minimum_due, b.due_at,
             COALESCE(p.paid, 0) AS paid,
             COALESCE(b.due_amount, 0) - COALESCE(p.paid, 0) AS outstanding
        FROM cards c
        LEFT JOIN card_bills b
               ON b.card_id = c.id
              AND b.cycle_key = (
                    SELECT MAX(b2.cycle_key) FROM card_bills b2
                    WHERE b2.card_id = c.id AND ${_Live.childIsLive('b2')}
                  )
              AND ${_Live.childIsLive('b')}
        LEFT JOIN (
              SELECT p.card_id, p.cycle_key, SUM(p.amount) AS paid
                FROM card_payments p
               WHERE ${_Live.childIsLive('p')}
                AND ${_kPaymentOwnsCash('p')}
               GROUP BY p.card_id, p.cycle_key
        ) p ON p.card_id = c.id AND p.cycle_key = b.cycle_key
       WHERE COALESCE(c.last4, '') <> ''
         AND (b.id IS NOT NULL OR COALESCE(p.paid, 0) > 0
              OR c.total_limit IS NOT NULL OR c.outstanding IS NOT NULL
              OR EXISTS (
                  SELECT 1 FROM card_payments p3
                   WHERE p3.card_id = c.id AND ${_Live.childIsLive('p3')}
                    AND ${_kPaymentOwnsCash('p3')}
                ))
       ORDER BY (b.due_amount - COALESCE(p.paid, 0)) DESC, c.issuer
    ''');
  }

  /// Every bill ever recorded for one card, newest cycle first.
  ///
  /// The detail page is the only place the history belongs: the Money list wants
  /// the current cycle, but "did last month's statement come in higher?" needs
  /// the rows behind it.
  Future<List<Map<String, Object?>>> cardBillHistory(int cardId) async {
    return _db.rawQuery(
      'SELECT b.* FROM card_bills b '
      'WHERE b.card_id = ? AND ${_Live.childIsLive('b')} '
      'ORDER BY b.cycle_key DESC',
      <Object?>[cardId],
    );
  }

  /// What the Cards list states about repayments no tile can carry.
  ///
  /// A repayment is invisible when the card row it landed on has no number the app
  /// can show — `slice|null`, `icici|null`, `rbl|null` in the owner's backup. Measured
  /// there before this method existed: 174 repayments worth ₹1,48,861.88 sat on rows
  /// `cardCycles` does not draw, and a screen that omits money does not read as
  /// *incomplete*, it reads as **owing more than you do**. `slice 0098` is the
  /// clearest case — it showed ₹14,706.90 paid while its issuer's other repayments sat
  /// on a row nothing drew.
  ///
  /// Returns null when there is nothing to say, so the caller prints no sentence at
  /// all rather than "0 repayments".
  ///
  /// Deliberately one statement for the whole list and not a per-tile number: `rbl`
  /// has money but no drawn card, so a per-tile line would drop it — the same silence
  /// in a smaller place.
  Future<({int count, double total})?> unattributedPayments() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT COUNT(*) AS n, COALESCE(SUM(p.amount), 0) AS total
        FROM card_payments p JOIN cards c ON c.id = p.card_id
       WHERE COALESCE(c.last4, '') = ''
         AND ${_Live.childIsLive('p')}
         AND ${_kPaymentOwnsCash('p')}
    ''');
    final int n = (rows.first['n'] as num?)?.toInt() ?? 0;
    if (n == 0) return null;
    return (count: n, total: (rows.first['total'] as num?)?.toDouble() ?? 0);
  }

  /// The numberless-card repayments one by one, so the owner can assign them.
  ///
  /// [unattributedPayments] answers "how much is invisible"; this is the list
  /// behind the sentence, each row carrying its issuer and date so an assignment
  /// can be made from evidence (the issuer's own card list) rather than a guess.
  Future<List<Map<String, Object?>>> unattributedPaymentRows({
    int limit = 300,
  }) async {
    return _db.rawQuery(
      '''
      SELECT p.*, c.issuer AS issuer, c.last4 AS last4, c.label AS label
        FROM card_payments p JOIN cards c ON c.id = p.card_id
       WHERE COALESCE(c.last4, '') = ''
         AND ${_Live.childIsLive('p')}
         AND ${_kPaymentOwnsCash('p')}
       ORDER BY p.paid_at DESC, p.id DESC
       LIMIT ?
    ''',
      <Object?>[limit],
    );
  }

  /// Cards that carry a last four, for the "assign to" picker.
  Future<List<Map<String, Object?>>> cardsWithTails() async {
    return _db.rawQuery('''
      SELECT id, issuer, last4, label
        FROM cards
       WHERE COALESCE(last4, '') <> ''
       ORDER BY issuer COLLATE NOCASE, last4 COLLATE NOCASE
    ''');
  }

  /// Move a numberless repayment onto a real card the owner chose.
  ///
  /// The payment's own amount and date are untouched; the cycle is re-filed
  /// against the target card's bill nearest that date. The row is marked
  /// `manual = 1` and its dedupe key includes its id, so a later repair cannot
  /// move it back or collide with a payment the target card already holds.
  Future<bool> assignCardPayment(int paymentId, int cardId) async {
    final List<Map<String, Object?>> payments = await _db.query(
      'card_payments',
      columns: <String>['id', 'amount', 'paid_at', 'message_id', 'movement_id'],
      where: 'id = ?',
      whereArgs: <Object?>[paymentId],
      limit: 1,
    );
    if (payments.isEmpty) return false;
    final List<Map<String, Object?>> cards = await _db.query(
      'cards',
      columns: <String>['id', 'last4'],
      where: "id = ? AND COALESCE(last4, '') <> ''",
      whereArgs: <Object?>[cardId],
      limit: 1,
    );
    if (cards.isEmpty) return false;
    final Map<String, Object?> p = payments.first;
    final double amount = (p['amount'] as num).toDouble();
    final int paidAt = (p['paid_at'] as num).toInt();
    final int? messageId = (p['message_id'] as num?)?.toInt();
    final String cycle = await _paymentCycleFor(_db, cardId, paidAt);
    final String key =
        'assigned_${paymentId}_${paymentKeyOf(cardId, amount, paidAt, messageId)}';
    final String movement =
        (p['movement_id'] as String?) ?? 'mv_legacy_$paymentId';
    final int changed = await _db.update(
      'card_payments',
      <String, Object?>{
        'card_id': cardId,
        'cycle_key': cycle,
        'dedupe_key': key,
        'manual': 1,
        'movement_id': movement,
      },
      where: 'id = ?',
      whereArgs: <Object?>[paymentId],
    );
    return changed > 0;
  }

  /// Record a manual settlement of a card cycle's remaining outstanding.
  ///
  /// Used when a bill was paid before SMSGrid saw the messages, or by a route
  /// that sent no SMS. It inserts an ordinary `card_payments` row with
  /// `source = 'manual'`, `message_id = NULL`, so every read (tile, hero, card
  /// detail) counts it once and the audit trail says a person recorded it.
  /// Returns the amount recorded, or null when there was nothing outstanding.
  Future<double?> settleCardCycle(int cardId, String cycleKey) async {
    final List<Map<String, Object?>> bills = await _db.rawQuery(
      '''
      SELECT b.due_amount AS due,
             COALESCE((
               SELECT SUM(p.amount) FROM card_payments p
                WHERE p.card_id = b.card_id AND p.cycle_key = b.cycle_key
                  AND ${_Live.childIsLive('p')}
                  AND ${_kPaymentOwnsCash('p')}
             ), 0) AS paid
        FROM card_bills b
       WHERE b.card_id = ? AND b.cycle_key = ? AND ${_Live.childIsLive('b')}
       LIMIT 1
    ''',
      <Object?>[cardId, cycleKey],
    );
    if (bills.isEmpty) return null;
    final double due = (bills.first['due'] as num).toDouble();
    final double paid = (bills.first['paid'] as num).toDouble();
    final double outstanding = due - paid;
    if (outstanding <= 0.005) return null;
    final int now = DateTime.now().millisecondsSinceEpoch;
    await _db.insert('card_payments', <String, Object?>{
      'card_id': cardId,
      'cycle_key': cycleKey,
      'amount': outstanding,
      'paid_at': now,
      'source': 'manual',
      'dedupe_key': 'manual_settle_${cardId}_${cycleKey}_$now',
      'message_id': null,
      'balance': null,
      'balance_account': null,
      'cash_at': now,
      'cash_message_id': null,
      'movement_id': 'mv_settle_${cardId}_${cycleKey}_$now',
      'manual': 1,
    });
    return outstanding;
  }

  /// Repayments for one cycle, for the card detail screen.
  ///
  /// This is the list the detail page draws and sums to decide whether a statement
  /// reads **settled**, so it must count exactly what the tile and `cardCycles`' `paid`
  /// count. It was the only payment reader in this file with no
  /// [_kPaymentOwnsCash] guard, and the result was one screen contradicting itself:
  /// "OUTSTANDING ₹5,000" above a bill-history row marked "settled", with a list
  /// captioned "each counted once" drawing the same payment twice.
  Future<List<Map<String, Object?>>> cardPaymentsFor(
    int cardId,
    String cycle,
  ) async {
    return _db.rawQuery(
      'SELECT p.* FROM card_payments p '
      'WHERE p.card_id = ? AND p.cycle_key = ? AND ${_Live.childIsLive('p')} '
      '  AND ${_kPaymentOwnsCash('p')} '
      'ORDER BY p.paid_at DESC',
      <Object?>[cardId, cycle],
    );
  }

  Future<Map<String, Object?>?> transactionFor(int messageId) async {
    // Through the live check, like every other read: a hidden message's money is
    // not money the owner is being shown. It also stops a stale id from surfacing a
    // figure the Money screen has already dropped.
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT t.* FROM transactions t '
      'JOIN messages m ON m.id = t.message_id '
      'WHERE t.message_id = ? AND ${_Live.whereOn('m')} '
      'LIMIT 1',
      <Object?>[messageId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// One message by id, or null if it is hidden or from a blocked sender.
  ///
  /// The list screens batch-load their messages, so there was no by-id read and the
  /// card detail page was querying `messages` through [db] with only `deleted = 0`.
  /// A blocked sender's money is out of every total, so its message must not open
  /// from a row either — two screens disagreeing about one row is the bug this
  /// class of read keeps producing.
  Future<Map<String, Object?>?> liveMessage(int messageId) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT m.* FROM messages m WHERE m.id = ? AND ${_Live.whereOn('m')} LIMIT 1',
      <Object?>[messageId],
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// Change what a parsed transaction says, because the owner knows better.
  ///
  /// The row is marked `manual = 1`: the migration repair re-derives rows from
  /// the SMS, and without the marker an upgrade would silently overwrite the
  /// correction. The source message is never touched.
  Future<bool> updateTransaction(
    int id, {
    String? category,
    String? merchant,
    String? kind,
  }) async {
    final Map<String, Object?> values = <String, Object?>{
      'category': ?category,
      'merchant': ?merchant,
      'kind': ?kind,
    };
    if (values.isEmpty) return false;
    values['manual'] = 1;
    final int changed = await _db.update(
      'transactions',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    return changed > 0;
  }

  /// Remove a transaction from every total and list, reversibly.
  ///
  /// `excluded = 1` rather than DELETE: the source SMS stays, the parser's row
  /// stays as evidence, and Undo is one UPDATE.
  Future<bool> setTransactionExcluded(int id, bool excluded) async {
    final int changed = await _db.update(
      'transactions',
      <String, Object?>{'excluded': excluded ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    return changed > 0;
  }

  /// Teach the category for every future transaction from [merchant].
  Future<void> learnMerchantCategory(String merchant, String category) async {
    final String key = merchantKeyOf(merchant);
    if (key.isEmpty) return;
    await _db.insert('merchant_rules', <String, Object?>{
      'merchant_key': key,
      'category': category,
      'created_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: sql.ConflictAlgorithm.replace);
  }

  Future<void> forgetMerchantCategory(String merchant) async {
    await _db.delete(
      'merchant_rules',
      where: 'merchant_key = ?',
      whereArgs: <Object?>[merchantKeyOf(merchant)],
    );
  }

  Future<List<Map<String, Object?>>> merchantRules() =>
      _db.query('merchant_rules', orderBy: 'merchant_key ASC');

  /// Every transaction as CSV, newest first, for a spreadsheet or a tax file.
  ///
  /// Built from the parsed rows, not the raw SMS: one row per movement the app
  /// knows about, with the source sender so a figure can be traced back. Values
  /// are RFC 4180 quoted, so a merchant containing a comma cannot shift columns.
  Future<String> transactionsCsv({int? sinceMs}) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      '''
      SELECT t.occurred_at, t.direction, t.kind, t.amount, t.currency,
             t.merchant, t.category, t.account, t.bank, t.instrument,
             t.balance, t.available_limit, t.due_amount, t.cash_flow,
             m.sender AS source
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE ${_Live.whereOn('m')}
         AND $_kTxnLive
         AND (? IS NULL OR t.occurred_at >= ?)
       ORDER BY t.occurred_at DESC, t.id DESC
    ''',
      <Object?>[sinceMs, sinceMs],
    );
    String esc(Object? v) {
      final String s = v == null ? '' : '$v';
      if (s.contains(RegExp(r'[",\r\n]'))) {
        return '"${s.replaceAll('"', '""')}"';
      }
      return s;
    }

    final StringBuffer out = StringBuffer(
      'date,direction,kind,amount,currency,merchant,category,account,bank,'
      'instrument,balance,available_limit,due_amount,cash_flow,source\n',
    );
    for (final Map<String, Object?> r in rows) {
      final int? at = (r['occurred_at'] as num?)?.toInt();
      final String date = at == null
          ? ''
          : DateTime.fromMillisecondsSinceEpoch(at).toIso8601String();
      out.writeln(
        <String>[
          date,
          esc(r['direction']),
          esc(r['kind']),
          esc(r['amount']),
          esc(r['currency']),
          esc(r['merchant']),
          esc(r['category']),
          esc(r['account']),
          esc(r['bank']),
          esc(r['instrument']),
          esc(r['balance']),
          esc(r['available_limit']),
          esc(r['due_amount']),
          esc(r['cash_flow']),
          esc(r['source']),
        ].join(','),
      );
    }
    return out.toString();
  }

  /// Debits grouped by spend category, for the breakdown strip.
  Future<List<Map<String, Object?>>> spendByCategory({int? sinceMs}) async {
    final String where = sinceMs != null ? 'AND t.occurred_at >= ?' : '';
    final List<Object?> args = sinceMs != null
        ? <Object?>[sinceMs]
        : <Object?>[];
    return _db.rawQuery('''
      SELECT COALESCE(t.category, 'other') AS name,
             COALESCE(SUM(t.amount), 0) AS amount,
             COUNT(*) AS count
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE $_kSpendOnly $where
         AND ${_Live.whereOn('m')}
       GROUP BY name
       HAVING SUM(t.amount) > 0
       ORDER BY amount DESC
    ''', args);
  }

  Future<List<Map<String, Object?>>> merchantSpend({
    int? sinceMs,
    int limit = 8,
  }) async {
    final String where = sinceMs != null ? 'AND t.occurred_at >= ?' : '';
    final List<Object?> args = <Object?>[?sinceMs, limit];
    return _db.rawQuery('''
      SELECT COALESCE(t.merchant, 'Unknown') AS name,
             COALESCE(SUM(t.amount), 0) AS amount,
             COUNT(*) AS count
        FROM transactions t
        JOIN messages m ON m.id = t.message_id
       WHERE $_kSpendOnly $where
         AND ${_Live.whereOn('m')}
       GROUP BY name
       HAVING SUM(t.amount) > 0
       ORDER BY amount DESC
       LIMIT ?
    ''', args);
  }

  /// The rows behind one slice of "Where it went" or "Top merchants", or the Movements
  /// list.
  ///
  /// The predicate is [$kSpendOnly] — the same one [spendByCategory] and
  /// [merchantSpend] build their tiles from, and the same one [filteredTotals] uses
  /// for the header. A drill-down that lists a different set from the tile above it
  /// puts a refund in a spend total ("₹700 across 2 entries" under a ₹500 tile) and
  /// makes the header's own number wrong, which is worse than the capped-list
  /// problem the header was introduced to fix. When [category] or [merchant] is
  /// given the list is a drill-down and takes that predicate; with neither it is
  /// the Movements list, which shows every parsed movement.
  ///
  /// **Card payments are read from `card_payments`, not from `transactions`.** One
  /// movement seen from both sides leaves two transaction rows and one payment row, and
  /// the Movements list drew the two: a ₹6,000 payment confirmed 25 hours late read
  /// "2 parsed", two −₹6,000 rows, under a hero saying −₹6,000 and a card saying
  /// ₹14,000 due. The `transactions` table cannot answer "is this the same movement?"
  /// — the fold keeps that answer in `card_payments`, and the echo's own message has no
  /// row there to point at — so this delegates to the same query the drill-down uses
  /// ([_cardPaymentMovements]), which carries the message id, sender and body the row
  /// needs to open its SMS. One shape for the money on screen, as the drill-downs were
  /// built to be.
  ///
  /// The message rows themselves are untouched: the inbox, the SMS and the tap-through
  /// are exactly as they were.
  Future<List<Map<String, Object?>>> transactions({
    int? sinceMs,
    int limit = 200,
    String? category,
    String? merchant,
  }) async {
    // The drill-downs behind "Where it went" and "Top merchants" are the same
    // rows as Movements, filtered: one query shape means a row can always open
    // the SMS it came from, wherever it is drawn.
    final bool drillDown = category != null || merchant != null;
    final List<String> conditions = <String>[];
    final List<Object?> args = <Object?>[];
    if (sinceMs != null) {
      conditions.add('t.occurred_at >= ?');
      args.add(sinceMs);
    }
    if (category != null) {
      conditions.add("COALESCE(t.category, 'other') = ?");
      args.add(category);
    }
    if (merchant != null) {
      conditions.add("COALESCE(t.merchant, 'Unknown') = ?");
      args.add(merchant);
    }
    if (drillDown) {
      conditions.add(_kSpendOnly);
    } else {
      // The Movements list draws card payments from the other table, below.
      conditions.add("t.kind <> 'card_payment'");
      conditions.add(_kTxnLive);
    }
    conditions.add(_Live.whereOn('m'));
    final String where = 'WHERE ${conditions.join(' AND ')}';

    if (drillDown) {
      args.add(limit);
      // The joined columns let any transaction row open the message it came from — and
      // the join is what makes a hidden message's money disappear from the movements
      // list, the same way it disappears from the totals.
      return _db.rawQuery(
        'SELECT t.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,'
        '       m.received_at AS received_at, m.category AS message_category,'
        '       m.starred AS starred, m.thread_id AS thread_id'
        '  FROM transactions t JOIN messages m ON m.id = t.message_id'
        ' $where ORDER BY t.occurred_at DESC, t.id DESC LIMIT ?',
        args,
      );
    }

    // The Movements list: every non-payment row above, and the card payments from
    // `card_payments` where one movement is one row. Merged and ordered here because
    // the two tables have no common sort, and re-capped so a busy month still opens
    // promptly — the list is a preview, and the caption says how many there are.
    final List<Map<String, Object?>> others = await _db.rawQuery(
      'SELECT t.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,'
      '       m.received_at AS received_at, m.category AS message_category,'
      '       m.starred AS starred, m.thread_id AS thread_id'
      '  FROM transactions t JOIN messages m ON m.id = t.message_id'
      ' $where ORDER BY t.occurred_at DESC, t.id DESC LIMIT ?',
      <Object?>[...args, limit],
    );
    final List<Map<String, Object?>> payments = await _cardPaymentMovements(
      sinceMs: sinceMs,
      limit: limit,
    );
    final List<Map<String, Object?>> merged =
        <Map<String, Object?>>[...others, ...payments]
          ..sort((Map<String, Object?> a, Map<String, Object?> b) {
            final int atA = ((a['occurred_at'] as num?) ?? 0).toInt();
            final int atB = ((b['occurred_at'] as num?) ?? 0).toInt();
            if (atA != atB) return atB.compareTo(atA);
            return ((b['id'] as num?) ?? 0).toInt().compareTo(
              ((a['id'] as num?) ?? 0).toInt(),
            );
          });
    return merged.length > limit ? merged.sublist(0, limit) : merged;
  }

  /// How many movements of [kind] there are in the window, and what they total.
  ///
  /// The drill-down list is capped at a few hundred rows so a phone opens it
  /// promptly, but the header used to total *what it rendered*: an owner with 450
  /// payments read "400 entries · ₹2,00,000 total" under a ₹2,25,000 tile, two taps
  /// apart, and the sentence described a subset as if it were the whole. This is the
  /// same aggregate the tile reads — same window, same cash test — so the header can
  /// state the real total and say plainly how many rows it is showing.
  Future<({int count, double total})> movementTotals(
    String kind, {
    int? sinceMs,
  }) async {
    if (kind == 'card_payment') {
      final List<Map<String, Object?>> rows = await _db.rawQuery(
        'SELECT COUNT(*) AS n, COALESCE(SUM(p.amount), 0) AS total'
        '  FROM card_payments p'
        ' WHERE ${_Live.childIsLive('p')}'
        '   AND ${_kPaymentOwnsCash('p')}'
        '   AND (? IS NULL OR p.cash_at >= ?)',
        <Object?>[sinceMs, sinceMs],
      );
      return (
        count: (rows.first['n'] as num?)?.toInt() ?? 0,
        total: (rows.first['total'] as num?)?.toDouble() ?? 0,
      );
    }
    final String where = sinceMs != null
        ? 'WHERE t.kind = ? AND t.occurred_at >= ? AND ${_Live.whereOn('m')} AND $_kTxnLive'
        : 'WHERE t.kind = ? AND ${_Live.whereOn('m')} AND $_kTxnLive';
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total'
      '  FROM transactions t JOIN messages m ON m.id = t.message_id'
      ' $where',
      <Object?>[kind, ?sinceMs],
    );
    return (
      count: (rows.first['n'] as num?)?.toInt() ?? 0,
      total: (rows.first['total'] as num?)?.toDouble() ?? 0,
    );
  }

  /// How many rows a category or merchant drill-down really has, and what they total.
  ///
  /// [transactions] caps at 200 rows so the screen opens promptly, and the header above
  /// it used to total what it had drawn — the same "subset dressed as the whole" the
  /// card-payment list was fixed for. A merchant with 300 payments read a total that
  /// was only the newest 200.
  ///
  /// The predicate is exactly the one [transactions] uses for the list below it
  /// ([$kSpendOnly] plus the same window and live-message test), and that is in turn
  /// the predicate the tile that opened this screen used. Re-deriving it here is how
  /// the header came to state a different set from the tile: it omitted `kind` and
  /// counted credits, so one ₹500 spend with a ₹200 refund read "₹700 total across 2
  /// entries" two taps from a ₹500 tile. One WHERE for the tile, the list and the
  /// header, or the header is a second definition of the same number.
  Future<({int count, double total})> filteredTotals({
    int? sinceMs,
    String? category,
    String? merchant,
  }) async {
    final List<String> conditions = <String>[];
    final List<Object?> args = <Object?>[];
    if (sinceMs != null) {
      conditions.add('t.occurred_at >= ?');
      args.add(sinceMs);
    }
    if (category != null) {
      conditions.add("COALESCE(t.category, 'other') = ?");
      args.add(category);
    }
    if (merchant != null) {
      conditions.add("COALESCE(t.merchant, 'Unknown') = ?");
      args.add(merchant);
    }
    conditions.add(_kSpendOnly);
    conditions.add(_Live.whereOn('m'));
    final String where = 'WHERE ${conditions.join(' AND ')}';
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n, COALESCE(SUM(t.amount), 0) AS total'
      '  FROM transactions t JOIN messages m ON m.id = t.message_id'
      ' $where',
      args,
    );
    return (
      count: (rows.first['n'] as num?)?.toInt() ?? 0,
      total: (rows.first['total'] as num?)?.toDouble() ?? 0,
    );
  }

  /// Every money movement of one kind, for the drill-down behind a total.
  ///
  /// "Paid to cards ₹4,02,280" is a number you cannot argue with until you can see
  /// the rows behind it — so the total is tappable and this is what it opens.
  ///
  /// `card_payment` is answered from `card_payments` rather than `transactions`,
  /// because one folded payment has two transaction rows (the bank's debit and the
  /// issuer's confirmation) against one payment row. Summing transactions printed
  /// ₹12,000 behind a ₹6,000 tile.
  Future<List<Map<String, Object?>>> transactionsOfKind(
    String kind, {
    int? sinceMs,
    int limit = 400,
  }) async {
    if (kind == 'card_payment') {
      return _cardPaymentMovements(sinceMs: sinceMs, limit: limit);
    }
    final String where = sinceMs != null
        ? 'WHERE t.kind = ? AND t.occurred_at >= ? AND ${_Live.whereOn('m')} AND $_kTxnLive'
        : 'WHERE t.kind = ? AND ${_Live.whereOn('m')} AND $_kTxnLive';
    return _db.rawQuery(
      'SELECT t.*, m.id AS message_id_ref, m.sender AS sender, m.body AS body,'
      '       m.received_at AS received_at, m.category AS category,'
      '       m.starred AS starred, m.thread_id AS thread_id'
      '  FROM transactions t'
      '  JOIN messages m ON m.id = t.message_id'
      ' $where'
      ' ORDER BY t.occurred_at DESC, t.id DESC LIMIT ?',
      <Object?>[kind, ?sinceMs, limit],
    );
  }

  /// One row per card payment, shaped like a transaction row so the same screen
  /// renders it.
  ///
  /// The row's `occurred_at` is the message's own time when there is one — the
  /// column the tile and the hero both window on — and `paid_at` for a payment
  /// recorded by hand. `amount` is the payment, not each side of it, so the list
  /// total can only ever agree with the tile above it.
  Future<List<Map<String, Object?>>> _cardPaymentMovements({
    int? sinceMs,
    int limit = 400,
  }) async {
    return _db.rawQuery(
      'SELECT p.id AS id, p.card_id AS card_id, p.amount AS amount,'
      '       p.source AS source, p.paid_at AS paid_at, p.cycle_key AS cycle_key,'
      '       p.cash_at AS occurred_at,'
      "       'card_payment' AS kind, 'debit' AS direction,"
      '       c.issuer AS issuer, c.last4 AS card_last4, c.label AS card_label,'
      '       COALESCE(p.balance, tp.balance) AS balance, tp.account AS account,'
      '       m.id AS message_id_ref, m.sender AS sender, m.body AS body,'
      '       m.received_at AS received_at, m.category AS category,'
      '       m.starred AS starred, m.thread_id AS thread_id'
      '  FROM card_payments p'
      '  JOIN cards c ON c.id = p.card_id'
      '  LEFT JOIN transactions tp ON tp.message_id = p.message_id'
      '  LEFT JOIN messages m ON m.id = p.message_id'
      ' WHERE ${_Live.childIsLive('p')}'
      '   AND ${_kPaymentOwnsCash('p')}'
      '   AND (? IS NULL OR p.cash_at >= ?)'
      ' ORDER BY p.cash_at DESC, p.id DESC LIMIT ?',
      <Object?>[sinceMs, sinceMs, limit],
    );
  }

  /// Every spend on one day, for the bar you tapped in the chart.
  Future<List<Map<String, Object?>>> spendOnDay({
    required int dayStartMs,
    required int dayEndMs,
  }) async {
    return _db.rawQuery(
      'SELECT t.*, m.sender AS sender, m.body AS body'
      '  FROM transactions t'
      '  JOIN messages m ON m.id = t.message_id'
      ' WHERE t.kind = \'spend\' AND t.occurred_at >= ? AND t.occurred_at < ?'
      '   AND ${_Live.whereOn('m')} AND $_kTxnLive'
      ' ORDER BY t.occurred_at DESC, t.id DESC',
      <Object?>[dayStartMs, dayEndMs],
    );
  }

  /// Latest delivery row per tracking id, so a parcel that sends five SMS shows
  /// one card with its newest status instead of five cards.
  ///
  /// A hidden tracking SMS drops its parcel: the card exists only to point back at
  /// the message, and leaving it would show a parcel whose source the user hid.
  Future<List<Map<String, Object?>>> deliveries() async {
    return _db.rawQuery('''
      SELECT d.*, m.received_at AS last_update_at FROM deliveries d
        JOIN messages m ON m.id = d.message_id
       WHERE ${_Live.whereOn('m')}
         AND d.id = (
           SELECT MAX(d2.id) FROM deliveries d2
            JOIN messages m2 ON m2.id = d2.message_id
            WHERE d2.tracking_id IS d.tracking_id
              AND ${_Live.whereOn('m2')}
         )
       ORDER BY d.id DESC
    ''');
  }

  /// Live messages scanned for coupon codes by the Offers screen. Offers can
  /// hide in any category (a bank's transaction promo, a spam SMS, a personal
  /// referral), so the scan is not limited to the classifier's promotion folder;
  /// the coupon parser rejects OTPs and messages without a code.
  Future<List<Map<String, Object?>>> offerMessages({int limit = 800}) async {
    return _db.rawQuery('''
      SELECT id, sender, body, received_at, category
        FROM messages
       WHERE deleted = 0 AND blocked = 0
       ORDER BY received_at DESC, id DESC
       LIMIT ?
    ''', <Object?>[limit]);
  }

  /// Investment orders joined to their source message, newest first.
  Future<List<Map<String, Object?>>> investmentOrders({int? sinceMs}) async {
    final List<Object?> args = <Object?>[];
    String where = _Live.whereOn('m');
    if (sinceMs != null) {
      where += ' AND i.created_at >= ?';
      args.add(sinceMs);
    }
    return _db.rawQuery('''
      SELECT i.id, i.message_id, i.name, i.kind, i.action, i.amount,
             i.units, i.nav, i.created_at, m.received_at, m.sender
        FROM investments i
        JOIN messages m ON m.id = i.message_id
       WHERE $where
       ORDER BY m.received_at DESC, i.id DESC
    ''', args);
  }

  /// Total invested (buy orders only) since [sinceMs].
  Future<double> investedSince(int sinceMs) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT COALESCE(SUM(i.amount), 0) AS total
        FROM investments i
        JOIN messages m ON m.id = i.message_id
       WHERE ${_Live.whereOn('m')}
         AND i.action = 'buy' AND i.created_at >= ?
    ''', <Object?>[sinceMs]);
    return ((rows.first['total'] as num?) ?? 0).toDouble();
  }

  /// Apply a PNR-status reply to the pending travel reminder it belongs to.
  static Future<void> _applyPnrStatusUpdate(
    sql.Transaction txn,
    PnrStatus ps, {
    required int now,
  }) async {
    final List<Map<String, Object?>> rows = await txn.query(
      'reminders',
      columns: <String>['id'],
      where: "kind = 'travel' AND status = 'pending' "
          'AND (issuer = ? OR ref_no = ?)',
      whereArgs: <Object?>['pnr:${ps.pnr}', ps.pnr],
      orderBy: 'id DESC',
      limit: 1,
    );
    if (rows.isEmpty) return;
    final Map<String, Object?> values = <String, Object?>{};
    if (ps.currentStatus != null) values['ticket_status'] = ps.currentStatus;
    if (ps.bookingStatus != null) values['booking_status'] = ps.bookingStatus;
    if (ps.coach != null) values['coach'] = ps.coach;
    if (ps.seat != null) values['seat'] = ps.seat;
    if (ps.chartStatus != null) values['chart_status'] = ps.chartStatus;
    if (ps.travelClass != null) values['travel_class'] = ps.travelClass;
    if (ps.trainNo != null) values['vehicle_no'] = ps.trainNo;
    if (ps.trainName != null) values['train_name'] = ps.trainName;
    if (ps.fromStation != null) values['from_code'] = ps.fromStation;
    if (ps.toStation != null) values['to_code'] = ps.toStation;
    if (ps.boardingPoint != null) values['boarding_point'] = ps.boardingPoint;
    if (ps.dueAt != null) values['due_at'] = ps.dueAt;
    values['pnr_checked_at'] = now;
    await txn.update(
      'reminders',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[(rows.first['id']! as num).toInt()],
    );
  }

  /// Record when the owner last asked for / received a PNR status update.
  Future<void> markPnrChecked(int reminderId, int atMs) async {
    await _db.update(
      'reminders',
      <String, Object?>{'pnr_checked_at': atMs},
      where: 'id = ?',
      whereArgs: <Object?>[reminderId],
    );
  }

  /// Mark a parcel delivered by hand, for when the courier's last SMS never
  /// arrives. Resolves its reminder in the same breath.
  Future<void> setDeliveryDelivered(int id) async {
    await _db.update(
      'deliveries',
      <String, Object?>{'status': 'delivered'},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    await resolveDeliveredParcels();
  }

  /// Hide a false-positive or finished parcel card without deleting its source
  /// SMS. Reversible so a mis-tap is never permanent.
  Future<void> setDeliveryDismissed(int id, {bool dismissed = true}) async {
    await _db.update(
      'deliveries',
      <String, Object?>{'dismissed': dismissed ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> markCodeUsed(int id) async {
    await _db.update(
      'codes',
      <String, Object?>{'used': 1},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> markRead(int messageId, {bool read = true}) async {
    await _db.update(
      'messages',
      <String, Object?>{'read': read ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[messageId],
    );
  }

  Future<void> markAllRead([String? category]) async {
    if (category == null || category == 'all') {
      await _db.rawUpdate(
        'UPDATE messages SET read = 1 WHERE read = 0 AND deleted = 0',
      );
    } else {
      await _db.update(
        'messages',
        <String, Object?>{'read': 1},
        where: 'category = ? AND read = 0',
        whereArgs: <Object?>[category],
      );
    }
  }

  Future<void> setStarred(int messageId, bool starred) async {
    await _db.update(
      'messages',
      <String, Object?>{'starred': starred ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[messageId],
    );
  }

  // -------------------------------------------------------------------------
  // bulk actions (selection mode)
  // -------------------------------------------------------------------------

  /// SQLite caps host parameters, so ids are chunked rather than one `IN (...)`.
  static const int _idChunk = 400;

  String _placeholders(int n) => List<String>.filled(n, '?').join(',');

  Future<void> markMany(Iterable<int> ids, {bool read = true}) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < list.length; i += _idChunk) {
        final List<int> part = list.sublist(
          i,
          i + _idChunk > list.length ? list.length : i + _idChunk,
        );
        await txn.rawUpdate(
          'UPDATE messages SET read = ? WHERE id IN (${_placeholders(part.length)})',
          <Object?>[read ? 1 : 0, ...part],
        );
      }
    });
  }

  Future<void> starMany(Iterable<int> ids, {bool starred = true}) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < list.length; i += _idChunk) {
        final List<int> part = list.sublist(
          i,
          i + _idChunk > list.length ? list.length : i + _idChunk,
        );
        await txn.rawUpdate(
          'UPDATE messages SET starred = ? WHERE id IN (${_placeholders(part.length)})',
          <Object?>[starred ? 1 : 0, ...part],
        );
      }
    });
  }

  /// Soft delete, like [deleteMessage]: the row stays so the device sweep does not
  /// re-import it as new.
  Future<int> deleteMany(Iterable<int> ids) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return 0;
    int touched = 0;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < list.length; i += _idChunk) {
        final List<int> part = list.sublist(
          i,
          i + _idChunk > list.length ? list.length : i + _idChunk,
        );
        touched += await txn.rawUpdate(
          'UPDATE messages SET deleted = 1 WHERE id IN (${_placeholders(part.length)})',
          <Object?>[...part],
        );
      }
    });
    return touched;
  }

  /// The thread ids behind a set of messages, for block/mute on a mixed selection.
  Future<Set<int>> threadIdsOf(Iterable<int> ids) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return <int>{};
    final Set<int> out = <int>{};
    for (int i = 0; i < list.length; i += _idChunk) {
      final List<int> part = list.sublist(
        i,
        i + _idChunk > list.length ? list.length : i + _idChunk,
      );
      final List<Map<String, Object?>> rows = await _db.rawQuery(
        'SELECT DISTINCT thread_id FROM messages '
        'WHERE id IN (${_placeholders(part.length)}) AND thread_id IS NOT NULL',
        <Object?>[...part],
      );
      for (final Map<String, Object?> r in rows) {
        out.add((r['thread_id']! as num).toInt());
      }
    }
    return out;
  }

  Future<void> setReminderStatus(int id, String status) async {
    await _db.update(
      'reminders',
      <String, Object?>{
        'status': status,
        'paid_at': status == 'pending'
            ? null
            : DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
    if (status != 'pending') {
      final List<Map<String, Object?>> rows = await _db.query(
        'reminders',
        where: "id = ? AND recurrence = 'monthly'",
        whereArgs: <Object?>[id],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        await _spawnNextMonthly(
          _db,
          rows.first,
          DateTime.now().millisecondsSinceEpoch,
        );
      }
    }
  }

  Future<void> setMessageCategory(int messageId, String category) async {
    await _db.update(
      'messages',
      <String, Object?>{'category': category, 'confidence': 1.0},
      where: 'id = ?',
      whereArgs: <Object?>[messageId],
    );
  }

  /// Move every message in a thread to [category] and learn a sender rule, so a
  /// correction sticks for future messages from that address.
  ///
  /// The rule pattern is anchored on the address but tolerant of the DLT suffix
  /// carriers append, because a bank's messages arrive as `VM-HDFCBK` one day and
  /// `VM-HDFCBANK` the next, and a correction that only covers one spelling is a
  /// correction the user has to make twice.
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
        final String pattern = senderRulePattern(address);
        final List<Map<String, Object?>> dup = await txn.query(
          'user_rules',
          columns: <String>['id'],
          where: 'kind = ? AND pattern = ?',
          whereArgs: <Object?>['sender', pattern],
          limit: 1,
        );
        if (dup.isEmpty) {
          await txn.insert('user_rules', <String, Object?>{
            'kind': 'sender',
            'pattern': pattern,
            'category': category,
            'weight': 9.0,
            'created_at': DateTime.now().millisecondsSinceEpoch,
            // A correction to 'spam' is a block in every sense the user cares
            // about, so it is marked the same way and undone by un-blocking.
            'source': category == 'spam' ? kRuleSourceBlock : null,
          });
        } else {
          await txn.update(
            'user_rules',
            <String, Object?>{
              'category': category,
              'source': category == 'spam' ? kRuleSourceBlock : null,
            },
            where: 'id = ?',
            whereArgs: <Object?>[dup.first['id']],
          );
        }
      }
    });
  }

  /// Build a sender rule pattern from a DLT address.
  ///
  /// `VM-HDFCBANK` becomes `^VM-HDFCBAN` so it keeps matching when the operator
  /// adds or drops a trailing character, while still being anchored enough that
  /// it cannot match a different bank.
  static String senderRulePattern(String address) {
    final String trimmed = address.trim();
    final RegExpMatch? dlt = RegExp(r'^([A-Za-z]{2})-([A-Za-z0-9]+)$')
        .firstMatch(trimmed);
    if (dlt != null) {
      final String entity = dlt.group(2)!;
      // Drop the trailing character: operators append and drop one as they
      // provision a header, and the brand stem is the part that is stable.
      final String stem = entity.length > 6
          ? entity.substring(0, entity.length - 1)
          : entity;
      // The two-letter operator prefix is optional, so the same brand is caught
      // whichever operator delivers it — and caught at all if it ever arrives bare.
      return '^(?:[A-Za-z]{2}-)?${RegExp.escape(stem)}';
    }
    final String digits = trimmed.replaceAll(RegExp(r'[^0-9]'), '');
    if (digits.length >= 10) return '^\\+?${RegExp.escape(digits)}\$';
    return '^${RegExp.escape(trimmed)}\$';
  }

  Future<List<UserRule>> userRules() async {
    final List<Map<String, Object?>> rows = await userRuleRows();
    final List<UserRule> rules = <UserRule>[];
    for (final Map<String, Object?> row in rows) {
      final UserRule? rule = UserRule.fromMap(row);
      if (rule != null) rules.add(rule);
    }
    return rules;
  }

  /// The raw rows, with their ids, so the rules screen can delete one by identity
  /// instead of by (pattern, category) — which deleted the wrong row when the
  /// user had added the same pattern twice.
  Future<List<Map<String, Object?>>> userRuleRows() =>
      _db.query('user_rules', orderBy: 'id DESC');

  Future<int> addUserRule(UserRule rule) async {
    return _db.insert('user_rules', <String, Object?>{
      ...rule.toMap(),
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> deleteUserRule(int id) async {
    await _db.delete('user_rules', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  // -------------------------------------------------------------------------
  // thread / message actions
  // -------------------------------------------------------------------------

  /// Soft-delete one message. The row stays so a re-sync cannot resurrect it.
  Future<void> deleteMessage(int messageId) async {
    await _db.update(
      'messages',
      <String, Object?>{'deleted': 1},
      where: 'id = ?',
      whereArgs: <Object?>[messageId],
    );
  }

  Future<void> archiveThread(int threadId, {bool archived = true}) async {
    await _db.update(
      'threads',
      <String, Object?>{'archived': archived ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
    );
  }

  /// Mute: keep sorting it where it is, but stop it from becoming an alarm.
  Future<void> muteThread(int threadId, {bool muted = true}) async {
    await _db.update(
      'threads',
      <String, Object?>{'muted': muted ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
    );
  }

  /// Block: treat the sender as spam from now on and learn the rule that does it.
  ///
  /// The learned rule is marked `source = 'block'` so [unblockThread] can find and
  /// remove exactly the rule a block created. A rule the user typed in Settings has
  /// no such mark, and un-blocking must never delete it.
  Future<void> blockThread(int threadId) async {
    await _db.transaction((sql.Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'threads',
        columns: <String>['address'],
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
        limit: 1,
      );
      await txn.update(
        'threads',
        <String, Object?>{'blocked': 1, 'category': 'spam'},
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
      );
      await txn.update(
        'messages',
        <String, Object?>{'blocked': 1, 'category': 'spam'},
        where: 'thread_id = ?',
        whereArgs: <Object?>[threadId],
      );
      if (rows.isNotEmpty) {
        final String pattern = senderRulePattern(
          rows.first['address']! as String,
        );
        final List<Map<String, Object?>> dup = await txn.query(
          'user_rules',
          columns: <String>['id', 'source'],
          where: 'kind = ? AND pattern = ?',
          whereArgs: <Object?>['sender', pattern],
          limit: 1,
        );
        if (dup.isEmpty) {
          await txn.insert('user_rules', <String, Object?>{
            'kind': 'sender',
            'pattern': pattern,
            'category': 'spam',
            'weight': 9.0,
            'created_at': DateTime.now().millisecondsSinceEpoch,
            'source': kRuleSourceBlock,
          });
        }
        // An existing rule is deliberately left alone, including its provenance.
        // Marking it `'block'` because a block happened to run would make
        // un-blocking delete a rule the user wrote by hand for that sender, which
        // is the one thing this column exists to prevent. The cost is that a rule
        // learned by a pre-v10 block cannot be attributed and therefore survives an
        // un-block: the user can still delete it in Settings.
      }
    });
  }

  /// Un-block: the inbox comes back, and the rule the block learned goes with it.
  ///
  /// Nothing wrote `blocked = 0` before this, so a block was permanent and the
  /// Settings screen had nothing to show the user what they had blocked. Both
  /// halves are undone here together: every message in the thread is un-blocked,
  /// and only rules a block created are deleted — a rule the user wrote by hand in
  /// Settings survives, even for the same sender.
  ///
  /// The thread keeps the `spam` label its messages carry by default. Guessing a
  /// new label would be a second, silent decision on top of the one the user just
  /// made; the next message from that sender reclassifies the thread on its own.
  Future<void> unblockThread(int threadId) async {
    await _db.transaction((sql.Transaction txn) async {
      final List<Map<String, Object?>> rows = await txn.query(
        'threads',
        columns: <String>['address'],
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
        limit: 1,
      );
      await txn.update(
        'threads',
        <String, Object?>{'blocked': 0},
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
      );
      await txn.update(
        'messages',
        <String, Object?>{'blocked': 0},
        where: 'thread_id = ?',
        whereArgs: <Object?>[threadId],
      );
      if (rows.isEmpty) return;

      final String pattern = senderRulePattern(
        rows.first['address']! as String,
      );
      await txn.delete(
        'user_rules',
        where: 'kind = ? AND pattern = ? AND source = ?',
        whereArgs: <Object?>['sender', pattern, kRuleSourceBlock],
      );

      // The messages keep their `spam` label, but the thread's own copy was stamped
      // by the block, so it is re-read from what its messages now say. Leaving it
      // as `spam` would put an un-blocked conversation under a label the user has
      // just rejected.
      final List<Map<String, Object?>> counts = await txn.rawQuery(
        'SELECT category, COUNT(*) AS n FROM messages '
        'WHERE thread_id = ? AND deleted = 0 GROUP BY category ORDER BY n DESC LIMIT 1',
        <Object?>[threadId],
      );
      final String category = counts.isEmpty
          ? 'personal'
          : (counts.first['category'] as String? ?? 'personal');
      await txn.update(
        'threads',
        <String, Object?>{'category': category},
        where: 'id = ?',
        whereArgs: <Object?>[threadId],
      );
    });
  }

  /// Every sender the user has blocked, for the Settings list that undoes it.
  ///
  /// `messageCount` counts only live rows: the number is there to say "this is the
  /// spammer who sent you 41 messages", and hidden ones were never theirs to see.
  Future<List<Map<String, Object?>>> blockedThreads() async {
    return _db.rawQuery('''
      SELECT t.id, t.address, t.name, t.blocked,
             t.last_at AS blocked_at,
             (SELECT COUNT(*) FROM messages m
               WHERE m.thread_id = t.id AND m.deleted = 0) AS message_count
        FROM threads t
       WHERE t.blocked = 1
       ORDER BY t.last_at DESC, t.id DESC
    ''');
  }

  /// Every sender with a flag set, for the Senders screen.
  ///
  /// One query for muted, archived and blocked together rather than three lists in
  /// the UI: they are three flags on one row, and a sender can be more than one at
  /// once. The screen groups them, so the flags travel with the row.
  ///
  /// `message_count` counts live rows only. It is there to say how much comes back
  /// if the owner undoes this, and a message they already hid was never theirs.
  Future<List<Map<String, Object?>>> sendersWithFlags() async {
    return _db.rawQuery('''
      SELECT t.id, t.address, t.name, t.muted, t.archived, t.blocked,
             t.category, t.last_at,
             -- blockedSenderCaption reads `blocked_at`, and the only stamp this
             -- app keeps is the thread's last activity. Aliased here rather than
             -- adding a column: a blocked sender's last message *is* when they
             -- were blocked, since blocking stops new ones being seen.
             t.last_at AS blocked_at,
             (SELECT COUNT(*) FROM messages m
               WHERE m.thread_id = t.id AND m.deleted = 0) AS message_count,
             (SELECT m.body FROM messages m
               WHERE m.thread_id = t.id AND m.deleted = 0
               ORDER BY m.received_at DESC, m.id DESC LIMIT 1) AS last_body
        FROM threads t
       WHERE t.muted = 1 OR t.archived = 1 OR t.blocked = 1
       ORDER BY t.last_at DESC, t.id DESC
    ''');
  }

  /// Set mute and archive together, for the one sheet that offers both.
  ///
  /// Null means "leave this flag alone", which is not the same as false: the
  /// long-press sheet changes one thing at a time and must not silently unmute a
  /// sender because the owner tapped Archive.
  Future<void> setThreadFlags(
    int threadId, {
    bool? muted,
    bool? archived,
  }) async {
    final Map<String, Object?> values = <String, Object?>{};
    if (muted != null) values['muted'] = muted ? 1 : 0;
    if (archived != null) values['archived'] = archived ? 1 : 0;
    if (values.isEmpty) return;
    await _db.update(
      'threads',
      values,
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
    );
  }

  /// Pin or unpin one conversation. Pinned threads get a compact strip at the
  /// top of the inbox so a bank or a person can stay one tap away without
  /// changing the newest-first message order.
  Future<void> setThreadPinned(int threadId, bool pinned) async {
    await _db.update(
      'threads',
      <String, Object?>{'pinned': pinned ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
    );
  }

  /// A custom name for a conversation; null restores contact/address naming.
  Future<void> setThreadDisplayName(int threadId, String? name) async {
    final String trimmed = (name ?? '').trim();
    await _db.update(
      'threads',
      <String, Object?>{'display_name': trimmed.isEmpty ? null : trimmed},
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
    );
  }

  /// Pinned conversations, newest activity first, with unread count and preview.
  Future<List<Map<String, Object?>>> pinnedThreads() async {
    return _db.rawQuery('''
      SELECT t.id, t.address, t.name, t.display_name, t.last_at, t.category,
             (SELECT COUNT(*) FROM messages m
               WHERE m.thread_id = t.id AND m.deleted = 0 AND m.blocked = 0
                 AND m.read = 0) AS unread,
             (SELECT m.body FROM messages m
               WHERE m.thread_id = t.id AND m.deleted = 0
               ORDER BY m.received_at DESC, m.id DESC LIMIT 1) AS preview
        FROM threads t
       WHERE t.pinned = 1 AND t.blocked = 0
       ORDER BY t.last_at DESC, t.id DESC
    ''');
  }

  /// Thread metadata for one conversation (used by the thread screen header).
  Future<Map<String, Object?>?> threadInfo(int threadId) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'threads',
      columns: <String>['id', 'address', 'name', 'display_name', 'pinned', 'muted',
        'archived', 'blocked', 'category', 'last_at'],
      where: 'id = ?',
      whereArgs: <Object?>[threadId],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> markThreadRead(int threadId, {bool read = true}) async {
    await _db.update(
      'messages',
      <String, Object?>{'read': read ? 1 : 0},
      where: 'thread_id = ? AND deleted = 0',
      whereArgs: <Object?>[threadId],
    );
  }

  /// Bulk category move for selected messages (does not teach a sender rule).
  Future<int> setMessagesCategory(Iterable<int> ids, String category) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return 0;
    int touched = 0;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < list.length; i += _idChunk) {
        final List<int> part = list.sublist(
          i,
          i + _idChunk > list.length ? list.length : i + _idChunk,
        );
        touched += await txn.rawUpdate(
          'UPDATE messages SET category = ?, confidence = 1.0 '
          'WHERE id IN (${_placeholders(part.length)})',
          <Object?>[category, ...part],
        );
      }
    });
    return touched;
  }

  /// Hide every live message in a conversation (local only; provider untouched).
  /// Returns the ids hidden so the caller can offer an exact Undo.
  Future<List<int>> hideThread(int threadId) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'messages',
      columns: <String>['id'],
      where: 'thread_id = ? AND deleted = 0',
      whereArgs: <Object?>[threadId],
    );
    final List<int> ids = <int>[
      for (final Map<String, Object?> r in rows) (r['id']! as num).toInt(),
    ];
    if (ids.isEmpty) return ids;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < ids.length; i += _idChunk) {
        final List<int> part = ids.sublist(
          i,
          i + _idChunk > ids.length ? ids.length : i + _idChunk,
        );
        await txn.rawUpdate(
          'UPDATE messages SET deleted = 1 WHERE id IN (${_placeholders(part.length)})',
          <Object?>[...part],
        );
      }
    });
    return ids;
  }

  Future<void> restoreMessages(Iterable<int> ids) async {
    final List<int> list = ids.toList();
    if (list.isEmpty) return;
    await _db.transaction((sql.Transaction txn) async {
      for (int i = 0; i < list.length; i += _idChunk) {
        final List<int> part = list.sublist(
          i,
          i + _idChunk > list.length ? list.length : i + _idChunk,
        );
        await txn.rawUpdate(
          'UPDATE messages SET deleted = 0 WHERE id IN (${_placeholders(part.length)})',
          <Object?>[...part],
        );
      }
    });
  }

  /// Count of blocked messages that are still live in the local database.
  Future<int> blockedMessageCount() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE deleted = 0 AND blocked = 1',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  /// Live messages whose only extracted code has already expired and arrived
  /// before [olderThanMs]. Used by the opt-in local cleanup assistant.
  Future<List<int>> oldOtpMessageIds({
    required int olderThanMs,
    required int nowMs,
  }) async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT DISTINCT m.id FROM messages m
       WHERE m.deleted = 0 AND m.blocked = 0
         AND m.received_at < ?
         AND EXISTS (SELECT 1 FROM codes c WHERE c.message_id = m.id
                       AND c.expires_at IS NOT NULL AND c.expires_at < ?)
         AND NOT EXISTS (SELECT 1 FROM codes c2 WHERE c2.message_id = m.id
                           AND c2.expires_at IS NOT NULL AND c2.expires_at >= ?)
       ORDER BY m.received_at DESC
    ''', <Object?>[olderThanMs, nowMs, nowMs]);
    return <int>[
      for (final Map<String, Object?> r in rows) (r['id']! as num).toInt(),
    ];
  }

  Future<List<int>> oldPromotionMessageIds({required int olderThanMs}) async {
    final List<Map<String, Object?>> rows = await _db.query(
      'messages',
      columns: <String>['id'],
      where: "deleted = 0 AND blocked = 0 AND category = 'promotion' AND received_at < ?",
      whereArgs: <Object?>[olderThanMs],
      orderBy: 'received_at DESC',
    );
    return <int>[
      for (final Map<String, Object?> r in rows) (r['id']! as num).toInt(),
    ];
  }

  Future<List<int>> blockedMessageIds() async {
    final List<Map<String, Object?>> rows = await _db.query(
      'messages',
      columns: <String>['id'],
      where: 'deleted = 0 AND blocked = 1',
      orderBy: 'received_at DESC',
    );
    return <int>[
      for (final Map<String, Object?> r in rows) (r['id']! as num).toInt(),
    ];
  }

  Future<int> hiddenMessageCount() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM messages WHERE deleted = 1',
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  // -------------------------------------------------------------------------
  // quick replies and scheduled SMS
  // -------------------------------------------------------------------------

  static const List<String> kDefaultQuickReplies = <String>[
    'In a meeting, will call you later.',
    'On my way',
    'Please call me later',
    "What's up",
    'Thank you',
  ];

  static const String kQuickRepliesKey = 'quick_replies';

  Future<List<String>> quickReplies() async {
    final String? raw = await getSetting(kQuickRepliesKey);
    if (raw == null || raw.trim().isEmpty) {
      return List<String>.from(kDefaultQuickReplies);
    }
    try {
      final dynamic decoded = jsonDecode(raw);
      if (decoded is List) {
        final List<String> out = <String>[
          for (final dynamic item in decoded)
            if (item is String && item.trim().isNotEmpty) item.trim(),
        ];
        if (out.isNotEmpty) return out;
      }
    } catch (_) {
      // A damaged preference falls back to the shipped list instead of breaking
      // the composer; saving any edit rewrites it.
    }
    return List<String>.from(kDefaultQuickReplies);
  }

  Future<void> setQuickReplies(List<String> replies) async {
    final List<String> clean = <String>[
      for (final String r in replies)
        if (r.trim().isNotEmpty) r.trim(),
    ];
    await setSetting(kQuickRepliesKey, jsonEncode(clean));
  }

  Future<int> addScheduledSms({
    required String to,
    required String body,
    required int sendAt,
    int? subscriptionId,
  }) async {
    return _db.insert('scheduled_sms', <String, Object?>{
      'to_address': to.trim(),
      'body': body,
      'send_at': sendAt,
      'subscription_id': subscriptionId,
      'status': 'pending',
      'created_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<List<Map<String, Object?>>> scheduledSms({bool pendingOnly = true}) async {
    return _db.query(
      'scheduled_sms',
      where: pendingOnly ? "status = 'pending'" : null,
      orderBy: 'send_at ASC, id ASC',
    );
  }

  Future<void> cancelScheduledSms(int id) async {
    await _db.update(
      'scheduled_sms',
      <String, Object?>{'status': 'cancelled'},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> updateScheduledSmsStatus(
    int id,
    String status, {
    int? sentAt,
    String? error,
  }) async {
    await _db.update(
      'scheduled_sms',
      <String, Object?>{
        'status': status,
        'sent_at': ?sentAt,
        'error': ?error,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// Remove only the seeded demo messages, leaving the user's own inbox alone.
  Future<int> removeDemoData() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery(
      "SELECT id FROM messages WHERE external_id LIKE 'demo\\_%' ESCAPE '\\'",
    );
    if (rows.isEmpty) return 0;
    await _db.transaction((sql.Transaction txn) async {
      for (final String table in <String>[
        'codes',
        'transactions',
        'reminders',
        'deliveries',
      ]) {
        await txn.rawDelete(
          'DELETE FROM $table WHERE message_id IN '
          "(SELECT id FROM messages WHERE external_id LIKE 'demo\\_%' ESCAPE '\\')",
        );
      }
      await txn.rawDelete(
        "DELETE FROM messages WHERE external_id LIKE 'demo\\_%' ESCAPE '\\'",
      );
    });
    return rows.length;
  }

  // -------------------------------------------------------------------------
  // SMS message export / import
  // -------------------------------------------------------------------------

  /// Every message SMSGrid holds (inbox and sent), oldest first, for export.
  ///
  /// Hidden (`deleted = 1`) rows are left out: hide means "not in my app", and
  /// exporting something the owner removed would resurrect it on the next
  /// import. Blocked senders' messages are still in the inbox database and are
  /// exported with their category so a move to a new phone does not silently
  /// lose them.
  Future<List<ExportedSms>> exportMessages() async {
    final List<Map<String, Object?>> rows = await _db.rawQuery('''
      SELECT sender, body, received_at, direction, read, starred, sim, category
        FROM messages
       WHERE deleted = 0
       ORDER BY received_at ASC, id ASC
    ''');
    return <ExportedSms>[
      for (final Map<String, Object?> r in rows)
        ExportedSms(
          sender: '${r['sender'] ?? ''}',
          body: '${r['body'] ?? ''}',
          receivedAt: ((r['received_at'] as num?) ?? 0).toInt(),
          direction: '${r['direction'] ?? 'in'}',
          read: ((r['read'] as num?) ?? 1).toInt() == 1,
          starred: ((r['starred'] as num?) ?? 0).toInt() == 1,
          sim: r['sim'] as String?,
          category: r['category'] as String?,
        ),
    ];
  }

  /// What an import would add, computed without writing anything.
  ///
  /// Uses the exact two keys [ingestMany] dedupes on: the external id and the
  /// `(sender, received_at, body)` content key. The same file imported twice
  /// therefore previews as "0 new, N already here" instead of promising rows
  /// it will skip.
  Future<SmsImportPreview> previewSmsImport(List<ExportedSms> incoming) async {
    final List<Map<String, Object?>> existing = await _db.rawQuery(
      'SELECT external_id, sender, received_at, body FROM messages',
    );
    final Set<String> ids = <String>{};
    final Set<String> content = <String>{};
    for (final Map<String, Object?> r in existing) {
      ids.add('${r['external_id'] ?? ''}');
      content.add(
        '${r['sender'] ?? ''}\u0000${r['received_at'] ?? 0}\u0000${r['body'] ?? ''}',
      );
    }
    int fresh = 0;
    int duplicates = 0;
    int inbound = 0;
    int outbound = 0;
    int? earliest;
    int? latest;
    final Set<String> senders = <String>{};
    for (final ExportedSms m in incoming) {
      final String key = '${m.sender}\u0000${m.receivedAt}\u0000${m.body}';
      final String id = smsImportExternalId(m);
      final bool dup = ids.contains(id) || content.contains(key);
      if (dup) {
        duplicates++;
      } else {
        fresh++;
        ids.add(id);
        content.add(key);
        if (m.direction == 'out') {
          outbound++;
        } else {
          inbound++;
        }
        if (m.sender.trim().isNotEmpty) senders.add(m.sender.trim());
        if (earliest == null || m.receivedAt < earliest) earliest = m.receivedAt;
        if (latest == null || m.receivedAt > latest) latest = m.receivedAt;
      }
    }
    return SmsImportPreview(
      total: incoming.length,
      fresh: fresh,
      duplicates: duplicates,
      inbound: inbound,
      outbound: outbound,
      senders: senders.length,
      earliest: earliest,
      latest: latest,
    );
  }

  /// Import messages into the app and re-run the one real parser over them.
  ///
  /// Every imported SMS goes through [ingestMany], so classification, OTPs,
  /// transactions, reminders and card payments are rebuilt from the message
  /// text with today's rules rather than trusting stale derived rows from
  /// another phone. Only fields that are facts about the message itself —
  /// sender, body, instant, direction, read, starred, SIM — come from the file.
  /// Imported rows never touch Android's system SMS provider.
  Future<SmsImportResult> importMessages(
    List<ExportedSms> incoming, {
    required RulesEngine engine,
  }) async {
    if (incoming.isEmpty) {
      return const SmsImportResult(
        imported: 0,
        skipped: 0,
        failed: 0,
        transactionsAdded: 0,
        remindersAdded: 0,
        codesAdded: 0,
      );
    }
    Future<int> countOf(String table) async {
      final List<Map<String, Object?>> r =
          await _db.rawQuery('SELECT COUNT(*) AS n FROM $table');
      return (r.first['n'] as num?)?.toInt() ?? 0;
    }

    final int txBefore = await countOf('transactions');
    final int remBefore = await countOf('reminders');
    final int codesBefore = await countOf('codes');
    final List<UserRule> rules = await userRules();
    final List<SmsRecord> records = <SmsRecord>[
      for (final ExportedSms m in incoming)
        SmsRecord(
          externalId: smsImportExternalId(m),
          sender: m.sender,
          body: m.body,
          receivedAt: m.receivedAt,
          direction: m.direction == 'out' ? 'out' : 'in',
          read: m.read,
          sim: m.sim,
        ),
    ];
    final int inserted = await ingestMany(
      records,
      engine: engine,
      userRules: rules,
    );
    // Starring is not part of ingest; copy it onto the rows that landed.
    final List<ExportedSms> starred = <ExportedSms>[
      for (final ExportedSms m in incoming)
        if (m.starred) m,
    ];
    if (starred.isNotEmpty) {
      await _db.transaction((sql.Transaction txn) async {
        for (final ExportedSms m in starred) {
          await txn.update(
            'messages',
            <String, Object?>{'starred': 1},
            where: 'external_id = ?',
            whereArgs: <Object?>[smsImportExternalId(m)],
          );
        }
      });
    }
    await resolveDeliveredParcels();
    await advanceRecurringReminders();
    final int txAfter = await countOf('transactions');
    final int remAfter = await countOf('reminders');
    final int codesAfter = await countOf('codes');
    return SmsImportResult(
      imported: inserted,
      skipped: incoming.length - inserted,
      failed: lastIngestFailures.length,
      transactionsAdded: txAfter > txBefore ? txAfter - txBefore : 0,
      remindersAdded: remAfter > remBefore ? remAfter - remBefore : 0,
      codesAdded: codesAfter > codesBefore ? codesAfter - codesBefore : 0,
    );
  }

  // -------------------------------------------------------------------------
  // backup / restore
  // -------------------------------------------------------------------------

  /// The tables a backup carries, parents before children.
  ///
  /// Watermarks are deliberately absent: `deviceHighWaterMark` exists so the next
  /// sweep starts where the last one stopped, and a watermark restored from another
  /// phone makes this one skip every message that arrived in between. Contact names
  /// are absent because this app never stores them.
  static const List<String> kBackupTables = <String>[
    'threads',
    'messages',
    'codes',
    'transactions',
    'reminders',
    'deliveries',
    'cards',
    'card_bills',
    'card_payments',
    'user_rules',
    'merchant_rules',
    'account_labels',
    'scheduled_sms',
    'investments',
  ];

  /// Settings worth carrying: preferences a person would notice losing, and
  /// nothing device-specific. A biometric lock restored onto a phone with no
  /// enrolled fingerprint would lock the owner out of their own balances.
  static const List<String> kBackupSettingKeys = <String>[
    'theme_mode',
    'notify_enabled',
    'notify_otp',
    'notify_reminders',
    'notify_backup',
    'notify_hide_content',
    'hide_numbers',
    'message_signature',
    'quick_replies',
    'default_sim_subscription_id',
    'time_24h',
    'font_scale',
  ];

  /// Everything a backup file carries, as plain JSON-safe maps.
  ///
  /// Rows are exported exactly as stored — including `deleted`, `blocked`,
  /// `starred` and `read` — because a restore that resurrects a message the owner
  /// hid, or marks unread something they had read, is not a restore.
  Future<Map<String, Object?>> exportPayload({String appVersion = ''}) async {
    final Map<String, Object?> tables = <String, Object?>{};
    for (final String table in kBackupTables) {
      tables[table] = await _db.query(table);
    }
    final List<Map<String, Object?>> settings = await _db.query(
      'settings',
      where:
          'key IN (${List<String>.filled(kBackupSettingKeys.length, '?').join(',')})',
      whereArgs: kBackupSettingKeys,
    );
    return <String, Object?>{
      'app': 'smsgrid',
      'appVersion': appVersion,
      'schemaVersion': kSchemaVersion,
      'exportedAt': DateTime.now().toUtc().toIso8601String(),
      'tables': tables,
      'settings': settings,
    };
  }

  /// Insert a payload's rows into this database. Additive unless [replaceAll].
  ///
  /// Returns how many rows were inserted per table, so the UI can say "1,204
  /// messages restored" instead of a spinner that ends in nothing.
  ///
  /// **Restored messages get `external_id = 'restored_<orig>'`.** This is not
  /// cosmetic. [reconcileDeviceMessages] marks every `sms_%` row it did not see in
  /// a full sweep as deleted — that is how a message the owner deleted on the phone
  /// leaves this app. A restore that kept the original `sms_` id would therefore
  /// have the very next sweep erase the entire restored passbook. The prefix also
  /// keeps a restored row out of the outbound `sent_` space.
  ///
  /// Idempotent because every insert is guarded: messages by external id and by
  /// the `(sender, received_at, body)` content key the ingest path already uses, so
  /// a restored row folds into a device copy of the same SMS rather than doubling
  /// it; children by their own natural keys.
  Future<Map<String, int>> restorePayload(
    Map<String, Object?> payload, {
    bool replaceAll = false,
  }) async {
    final Map<String, Object?> tables =
        (payload['tables'] as Map<String, Object?>?) ??
        const <String, Object?>{};
    final Map<String, int> inserted = <String, int>{
      for (final String t in kBackupTables) t: 0,
    };

    await _db.transaction<Map<String, int>>((sql.Transaction txn) async {
      if (replaceAll) {
        // Children first: card_bills references cards, and every entity table
        // references a message that is about to disappear.
        for (final String table in kBackupTables.reversed) {
          await txn.delete(table);
        }
        // Derived from messages (not carried in the file): re-parsed below.
        await txn.delete('bookings');
      }

      final Map<int, int> threadIdMap = <int, int>{};
      final Map<int, int> messageIdMap = <int, int>{};

      for (final Map<String, Object?> row in _rowsOf(tables, 'threads')) {
        final String address = '${row['address'] ?? ''}';
        if (address.isEmpty) continue;
        final List<Map<String, Object?>> found = await txn.query(
          'threads',
          columns: <String>['id'],
          where: 'address = ?',
          whereArgs: <Object?>[address],
          limit: 1,
        );
        if (found.isNotEmpty) {
          threadIdMap[(row['id']! as num).toInt()] = (found.first['id']! as num)
              .toInt();
          continue;
        }
        final int newId = await txn.insert('threads', _withoutId(row));
        threadIdMap[(row['id']! as num).toInt()] = newId;
        inserted['threads'] = inserted['threads']! + 1;
      }

      for (final Map<String, Object?> row in _rowsOf(tables, 'messages')) {
        final String externalId = 'restored_${row['external_id'] ?? row['id']}';
        final List<Map<String, Object?>> found = await txn.query(
          'messages',
          columns: <String>['id'],
          where: 'external_id = ? OR (sender = ? AND received_at = ? AND body = ?)',
          whereArgs: <Object?>[
            externalId,
            row['sender'],
            row['received_at'],
            row['body'],
          ],
          limit: 1,
        );
        if (found.isNotEmpty) {
          // Already here — either from an earlier restore or because the device
          // still has the SMS. Either way the children below must point at the
          // row that exists, not the one in the file.
          messageIdMap[(row['id']! as num).toInt()] =
              (found.first['id']! as num).toInt();
          continue;
        }
        final Map<String, Object?> values = _withoutId(row);
        values['external_id'] = externalId;
        final int? mappedThread =
            threadIdMap[(row['thread_id'] as num?)?.toInt() ?? -1];
        if (mappedThread != null) values['thread_id'] = mappedThread;
        final int newId = await txn.insert('messages', values);
        messageIdMap[(row['id']! as num).toInt()] = newId;
        inserted['messages'] = inserted['messages']! + 1;
      }

      // Entity tables: each carries a message_id that must be remapped, and each
      // has its own natural key so a second restore is a no-op.
      for (final String table in <String>[
        'codes',
        'transactions',
        'reminders',
        'deliveries',
        'investments',
      ]) {
        for (final Map<String, Object?> row in _rowsOf(tables, table)) {
          final int? newMessageId =
              messageIdMap[(row['message_id'] as num?)?.toInt() ?? -1];
          // A child whose message was not in the payload cannot be attached to
          // anything. Dropping it is the only honest option; inserting it against
          // a guessed message would put a bill on a stranger's SMS.
          if (newMessageId == null) continue;
          final Map<String, Object?> values = _withoutId(row)
            ..['message_id'] = newMessageId;
          final String key = table == 'reminders'
              ? 'message_id = ? AND (fingerprint IS ? OR title IS ?)'
              : table == 'codes'
              ? 'message_id = ? AND code = ?'
              : 'message_id = ? AND id = id';
          final List<Object?> keyArgs = table == 'reminders'
              ? <Object?>[newMessageId, row['fingerprint'], row['title']]
              : table == 'codes'
              ? <Object?>[newMessageId, row['code']]
              : <Object?>[newMessageId];
          final List<Map<String, Object?>> found = await txn.query(
            table,
            columns: <String>['id'],
            where: key,
            whereArgs: keyArgs,
            limit: 1,
          );
          if (found.isNotEmpty) continue;
          await txn.insert(table, values);
          inserted[table] = inserted[table]! + 1;
        }
      }

      final Map<int, int> cardIdMap = <int, int>{};
      for (final Map<String, Object?> row in _rowsOf(tables, 'cards')) {
        final List<Map<String, Object?>> found = await txn.query(
          'cards',
          columns: <String>['id'],
          where: 'issuer = ? AND last4 IS ?',
          whereArgs: <Object?>[row['issuer'], row['last4']],
          limit: 1,
        );
        if (found.isNotEmpty) {
          cardIdMap[(row['id']! as num).toInt()] = (found.first['id']! as num)
              .toInt();
          continue;
        }
        final int newId = await txn.insert('cards', _withoutId(row));
        cardIdMap[(row['id']! as num).toInt()] = newId;
        inserted['cards'] = inserted['cards']! + 1;
      }

      for (final String table in <String>['card_bills', 'card_payments']) {
        for (final Map<String, Object?> row in _rowsOf(tables, table)) {
          final int? newCardId =
              cardIdMap[(row['card_id'] as num?)?.toInt() ?? -1];
          if (newCardId == null) continue;
          final Map<String, Object?> values = _withoutId(row)
            ..['card_id'] = newCardId;
          final int? newMessageId =
              messageIdMap[(row['message_id'] as num?)?.toInt() ?? -1];
          if (newMessageId != null) values['message_id'] = newMessageId;
          final List<Map<String, Object?>> found = await txn.query(
            table,
            columns: <String>['id'],
            where: table == 'card_bills'
                ? 'card_id = ? AND cycle_key = ?'
                : 'card_id = ? AND dedupe_key = ?',
            whereArgs: <Object?>[
              newCardId,
              table == 'card_bills' ? row['cycle_key'] : row['dedupe_key'],
            ],
            limit: 1,
          );
          if (found.isNotEmpty) continue;
          await txn.insert(table, values);
          inserted[table] = inserted[table]! + 1;
        }
      }

      for (final Map<String, Object?> row in _rowsOf(tables, 'scheduled_sms')) {
        final String toAddr = '${row['to_address'] ?? ''}'.trim();
        final String smsBody = '${row['body'] ?? ''}';
        final int sendAt = ((row['send_at'] as num?) ?? 0).toInt();
        if (toAddr.isEmpty || smsBody.isEmpty || sendAt <= 0) continue;
        final List<Map<String, Object?>> found = await txn.query(
          'scheduled_sms',
          columns: <String>['id'],
          where: 'to_address = ? AND body = ? AND send_at = ?',
          whereArgs: <Object?>[toAddr, smsBody, sendAt],
          limit: 1,
        );
        if (found.isNotEmpty) continue;
        await txn.insert('scheduled_sms', _withoutId(row));
        inserted['scheduled_sms'] = inserted['scheduled_sms']! + 1;
      }

      for (final Map<String, Object?> row in _rowsOf(tables, 'user_rules')) {
        final List<Map<String, Object?>> found = await txn.query(
          'user_rules',
          columns: <String>['id'],
          where: 'kind = ? AND pattern = ?',
          whereArgs: <Object?>[row['kind'], row['pattern']],
          limit: 1,
        );
        if (found.isNotEmpty) continue;
        await txn.insert('user_rules', _withoutId(row));
        inserted['user_rules'] = inserted['user_rules']! + 1;
      }

      for (final Map<String, Object?> row in _rowsOf(
        tables,
        'merchant_rules',
      )) {
        final String key = '${row['merchant_key'] ?? ''}';
        if (key.isEmpty) continue;
        final List<Map<String, Object?>> found = await txn.query(
          'merchant_rules',
          columns: <String>['merchant_key'],
          where: 'merchant_key = ?',
          whereArgs: <Object?>[key],
          limit: 1,
        );
        if (found.isNotEmpty) continue;
        await txn.insert('merchant_rules', row);
        inserted['merchant_rules'] = (inserted['merchant_rules'] ?? 0) + 1;
      }

      for (final Map<String, Object?> row in _rowsOf(tables, 'account_labels')) {
        final String key = '${row['account_key'] ?? ''}';
        if (key.isEmpty) continue;
        final List<Map<String, Object?>> found = await txn.query(
          'account_labels',
          columns: <String>['account_key'],
          where: 'account_key = ?',
          whereArgs: <Object?>[key],
          limit: 1,
        );
        if (found.isNotEmpty) continue;
        await txn.insert('account_labels', row);
        inserted['account_labels'] = (inserted['account_labels'] ?? 0) + 1;
      }

      for (final Map<String, Object?> row in _rowsOf(payload, 'settings')) {
        final String? key = row['key'] as String?;
        if (key == null || !kBackupSettingKeys.contains(key)) continue;
        await txn.insert(
          'settings',
          row,
          conflictAlgorithm: sql.ConflictAlgorithm.replace,
        );
        inserted['settings'] = (inserted['settings'] ?? 0) + 1;
      }

      return inserted;
    });
    // A restored payload predates this schema's `thread_key` (schema 11 wrote no
    // such column), so its rows arrive with the key NULL and every conversation
    // would show only the messages that came in through ingest. Fill them first
    // and rank second, so the tier is computed over a complete inbox.
    await backfillThreadKeys();
    // A backup carries whatever card rows the build that wrote it had, and the
    // build that wrote this one minted a numberless card per alert. Restoring it
    // without the repair would restore the −₹64,843.22 row and keep it until the
    // next app upgrade — so the same repair the version bump runs is run here,
    // against the rows that just arrived.
    await repairNumberlessCards();
    await _backfillBookings(_db);
    await _backfillTravelDetails(_db);
    return inserted;
  }

  /// Resolve numberless card rows in place. Exposed for the repair's idempotence
  /// test, which must prove a second run moves nothing.
  @visibleForTesting
  Future<void> repairNumberlessCards() => _applyV13(_db);

  /// How many messages a payload would add, for the "restore 1,204 messages?"
  /// preview that comes before anything is written.
  Future<int> previewRestore(Map<String, Object?> payload) async {
    final List<Map<String, Object?>> rows = _rowsOf(
      (payload['tables'] as Map<String, Object?>?) ?? const <String, Object?>{},
      'messages',
    );
    int missing = 0;
    for (final Map<String, Object?> row in rows) {
      final List<Map<String, Object?>> found = await _db.query(
        'messages',
        columns: <String>['id'],
        where:
            'external_id = ? OR (sender = ? AND received_at = ? AND body = ?)',
        whereArgs: <Object?>[
          'restored_${row['external_id'] ?? row['id']}',
          row['sender'],
          row['received_at'],
          row['body'],
        ],
        limit: 1,
      );
      if (found.isEmpty) missing++;
    }
    return missing;
  }

  static List<Map<String, Object?>> _rowsOf(
    Map<String, Object?> tables,
    String name,
  ) {
    final Object? raw = tables[name];
    if (raw is! List) return const <Map<String, Object?>>[];
    return <Map<String, Object?>>[
      for (final Object? row in raw)
        if (row is Map) Map<String, Object?>.from(row),
    ];
  }

  /// A row without its primary key, so SQLite assigns a new one.
  static Map<String, Object?> _withoutId(Map<String, Object?> row) {
    final Map<String, Object?> values = Map<String, Object?>.from(row);
    values.remove('id');
    return values;
  }

  // -------------------------------------------------------------------------
  // encrypted file backup
  // -------------------------------------------------------------------------

  /// A backup file's suggested name: `smsgrid-backup-20261210.sgrid`.
  ///
  /// The date is the day it was made, not the day it is restored, so somebody
  /// keeping three files can tell them apart in a file manager.
  static String backupFileName({DateTime? at}) {
    final DateTime d = at ?? DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'smsgrid-backup-${d.year}${two(d.month)}${two(d.day)}.sgrid';
  }

  /// Seal the whole database into one encrypted file.
  ///
  /// Two slow steps, both off the UI thread by the caller's `Future`: the key
  /// derivation (~845 ms at 210,000 PBKDF2 rounds) and AES-GCM over the gzipped
  /// payload. That is why the backup screen shows "Preparing…" before it writes —
  /// a frozen screen at that moment reads as a hang.
  ///
  /// The passphrase is never stored, and there is no recovery: the file opens only
  /// for someone who knows it. That sentence is in the UI too.
  Future<Uint8List> exportBackup(
    String passphrase, {
    String appVersion = '',
    int iterations = kBackupIterations,
  }) async {
    final Map<String, Object?> payload = await exportPayload(
      appVersion: appVersion,
    );
    return BackupCodec.seal(payload, passphrase, iterations: iterations);
  }

  /// Read a backup file and count what it would add, without writing anything.
  ///
  /// This is what makes restore safe to offer: the owner sees "1,204 messages, 340
  /// payments" before a row is touched, and a wrong passphrase or a corrupt file
  /// fails here rather than half-way through an insert.
  Future<BackupPreview> inspectBackup(
    Uint8List bytes,
    String passphrase,
  ) async {
    final Map<String, Object?> payload = await BackupCodec.open(
      bytes,
      passphrase,
    );
    final Map<String, Object?> tables =
        (payload['tables'] as Map<String, Object?>?) ??
        const <String, Object?>{};
    int len(String name) {
      final Object? rows = tables[name];
      return rows is List ? rows.length : 0;
    }

    return BackupPreview(
      exportedAt: payload['exportedAt'] as String?,
      appVersion: payload['appVersion'] as String?,
      schemaVersion: (payload['schemaVersion'] as num?)?.toInt(),
      messagesInFile: len('messages'),
      messagesToAdd: await previewRestore(payload),
      transactionsInFile: len('transactions'),
      remindersInFile: len('reminders'),
      payload: payload,
    );
  }

  /// Write an inspected backup into this database.
  ///
  /// Takes the payload [inspectBackup] already decrypted, so the passphrase is
  /// typed once rather than again at the moment of committing.
  Future<Map<String, int>> applyBackup(
    Map<String, Object?> payload, {
    bool replaceAll = false,
  }) async {
    final Map<String, int> inserted = await restorePayload(
      payload,
      replaceAll: replaceAll,
    );
    return inserted;
  }

  /// Erase everything this app holds — messages and the ledger built from them.
  ///
  /// Children before parents: the card ledger used to be left behind entirely, so
  /// "delete all data" emptied the inbox and kept a card and its bill, which then
  /// rendered a debt with no message behind it.
  Future<void> clearAll({bool includeRules = false}) async {
    await _db.transaction((sql.Transaction txn) async {
      final List<String> tables = <String>[
        'bookings',
        'codes',
        'deliveries',
        'reminders',
        'transactions',
        'card_payments',
        'card_bills',
        'cards',
        'messages',
        'threads',
        if (includeRules) 'user_rules',
      ];
      for (final String table in tables) {
        await txn.delete(table);
      }
    });
  }

  Future<void> close() => _db.close();
}

/// One SMS on its way into the store.
///
/// A plain value object rather than a long argument list, because the sweep now
/// hands over a batch and a nine-parameter positional call repeated in a loop is
/// how arguments get swapped.
class SmsRecord {
  const SmsRecord({
    required this.externalId,
    required this.sender,
    required this.body,
    required this.receivedAt,
    this.direction = 'in',
    this.read = false,
    this.sim,
    this.threadName,
  });

  /// Platform id, prefixed with the source that produced it (`sms_`, `demo_`).
  final String externalId;
  final String sender;
  final String body;
  final int receivedAt;
  final String direction;
  final bool read;
  final String? sim;
  final String? threadName;
}

/// The one definition of "this row is still part of the user's inbox".
///
/// Hiding and blocking are both soft: the row stays in the database so a re-sync
/// cannot resurrect it and so the decision is reversible. That means every read
/// has to agree to ignore it, and before this helper they did not — the inbox
/// list filtered on `deleted`, but the OTP banner, the reminder scheduler, the
/// passbook totals and the card ledger all still counted a message the user had
/// explicitly hidden. A hidden bill kept alarming, a hidden OTP kept showing a
/// live countdown, and a hidden spend still moved the month's total, which made
/// the one workflow this app exists for — correcting a mis-parsed amount —
/// impossible.
///
/// [alias] is the table alias of `messages` in the query. Use [exists] or
/// [orNoMessage] for a child table (`transactions`, `codes`, `card_bills`) read
/// without a join, and [join] + [where] when the message is joined.
/// `message_id = 0` rows (a manually added reminder) have no message at all and
/// are always live.
/// One account's own movements inside a fold window, as a running total per instant.
///
/// A balance printed by the bank is a position at an instant. Two sightings are one
/// position when the second is what the first would read after only the account's
/// own movements — not merely when the two numbers match. A bank re-sending its
/// alert after a coffee repeats the payment and prints the coffee-adjusted number;
/// a second real payment of the same amount prints a different one. The number alone
/// cannot tell those apart, so the movements between the two instants are replayed.
class _AccountWalk {
  _AccountWalk(this.at, this.running);

  /// Instants of the account's own movements, strictly ascending.
  final List<int> at;

  /// The cumulative net movement at each entry of [at].
  final List<double> running;

  /// What the account should read at [to], given it read [was] at [from].
  ///
  /// Null when no movement sits between the two instants: then nothing explains a
  /// difference, and the caller must not treat the sighting as the same position.
  double? balanceAt({required int from, required int to, required double was}) {
    final int lo = _countAtOrBefore(from);
    final int hi = _countAtOrBefore(to);
    if (lo == hi) return null;
    return was + (running[hi - 1] - (lo == 0 ? 0 : running[lo - 1]));
  }

  /// How many entries are at or before [t].
  int _countAtOrBefore(int t) {
    int lo = 0;
    int hi = at.length;
    while (lo < hi) {
      final int mid = (lo + hi) >> 1;
      if (at[mid] <= t) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }
}

class _Live {
  const _Live._();

  /// `EXISTS (SELECT 1 FROM messages __live WHERE __live.id = <ref>)`.
  ///
  /// The subquery carries the live conditions itself, so `message_id = 0` finds no
  /// row and is excluded — which is why callers that must keep manual rows use
  /// [orNoMessage] instead.
  static String exists(String messageRef) =>
      '''
    EXISTS (SELECT 1 FROM messages __live
             WHERE __live.id = $messageRef
               AND __live.deleted = 0 AND __live.blocked = 0)''';

  /// [exists], or true when there is no message behind the row.
  ///
  /// Only child tables with a nullable-or-zero `message_id` need this: a reminder
  /// added by hand has `message_id = 0` because there is no SMS it came from, and a
  /// card bill recorded without a source message has NULL. Neither can be hidden,
  /// and hiding every message must not delete a task the user typed themselves.
  static String orNoMessage(String messageIdColumn) =>
      '($messageIdColumn = 0 OR $messageIdColumn IS NULL OR ${exists(messageIdColumn)})';

  /// The same, for a child table referred to by [alias].
  static String childIsLive(String alias, {String column = 'message_id'}) =>
      orNoMessage('$alias.$column');

  /// The live condition written for a caller that joins `messages` itself under
  /// its own [alias], so every query can say "live" without a second join.
  static String whereOn(String alias) =>
      '$alias.deleted = 0 AND $alias.blocked = 0';
}

/// What a backup file holds, read before anything is written.
///
/// [messagesToAdd] is the number that matters: it counts what is *missing* here,
/// so a second restore of the same file honestly offers to add nothing rather
/// than promising 1,204 and quietly inserting zero.
class BackupPreview {
  const BackupPreview({
    required this.exportedAt,
    required this.appVersion,
    required this.schemaVersion,
    required this.messagesInFile,
    required this.messagesToAdd,
    required this.transactionsInFile,
    required this.remindersInFile,
    required this.payload,
  });

  final String? exportedAt;
  final String? appVersion;
  final int? schemaVersion;
  final int messagesInFile;
  final int messagesToAdd;
  final int transactionsInFile;
  final int remindersInFile;

  /// The decrypted payload, carried so [Store.applyBackup] does not need the
  /// passphrase a second time.
  final Map<String, Object?> payload;
}

/// The WHERE/args pair shared by the page query and the count query, so the two
/// can never drift into disagreeing about what "this filter" means.
class _Filter {
  _Filter({
    this.category,
    this.unread,
    this.starred,
    this.search,
    this.archivedOnly = false,
    this.blockedOnly = false,
    this.sinceMs,
    this.untilMs,
    this.minAmount,
    this.maxAmount,
  });

  final String? category;
  final bool? unread;
  final bool? starred;
  final String? search;
  final int? sinceMs;
  final int? untilMs;
  final double? minAmount;
  final double? maxAmount;
  final bool blockedOnly;

  /// True only for the Archived pill.
  ///
  /// Archiving is a per-thread flag, and the default everywhere is *not* to show
  /// those rows: an archived sender is one the owner asked to stop seeing, so an
  /// inbox that still lists it has not archived anything. The alternative — hide
  /// them with no way back — is the bug blocking had before unblocking existed.
  final bool archivedOnly;

  /// Escapes LIKE wildcards. Without this, searching for `50%` matches every
  /// message and searching for `a_b` matches `axb`.
  static String _like(String raw) {
    return '%${raw.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_')}%';
  }

  List<Object?> get args {
    final List<Object?> out = <Object?>[];
    if (category != null && category != 'all') out.add(category);
    final String? q = search?.trim();
    if (q != null && q.isNotEmpty) {
      final String like = _like(q);
      out
        ..add(like)
        ..add(like)
        ..add(like);
    }
    if (sinceMs != null) out.add(sinceMs);
    if (untilMs != null) out.add(untilMs);
    if (minAmount != null) out.add(minAmount);
    if (maxAmount != null) out.add(maxAmount);
    return out;
  }

  String where(String alias) {
    final List<String> clauses = <String>[
      '$alias.deleted = 0',
      blockedOnly ? '$alias.blocked = 1' : '$alias.blocked = 0',
    ];
    // Archived is a thread flag, so the condition has to reach `threads` through
    // the message's own thread_id rather than through the caller's join: the
    // count query has no join at all, and the two must agree about the same list.
    final String archived =
        'EXISTS (SELECT 1 FROM threads __arch WHERE __arch.id = $alias.thread_id AND __arch.archived = 1)';
    if (!blockedOnly) clauses.add(archivedOnly ? archived : 'NOT $archived');
    if (category != null && category != 'all') {
      clauses.add('$alias.category = ?');
    }
    if (unread == true) clauses.add('$alias.read = 0');
    if (starred == true) clauses.add('$alias.starred = 1');
    if (search != null && search!.trim().isNotEmpty) {
      clauses.add(
        '($alias.body LIKE ? ESCAPE \'\\\' OR $alias.sender LIKE ? ESCAPE \'\\\' '
        'OR EXISTS (SELECT 1 FROM transactions t WHERE t.message_id = $alias.id '
        'AND CAST(t.amount AS TEXT) LIKE ? ESCAPE \'\\\'))',
      );
    }
    if (sinceMs != null) clauses.add('$alias.received_at >= ?');
    if (untilMs != null) clauses.add('$alias.received_at < ?');
    if (minAmount != null || maxAmount != null) {
      final String amountWhere = <String>[
        'tt.message_id = $alias.id',
        'COALESCE(tt.excluded, 0) = 0',
        if (minAmount != null) 'tt.amount >= ?',
        if (maxAmount != null) 'tt.amount <= ?',
      ].join(' AND ');
      clauses.add(
        'EXISTS (SELECT 1 FROM transactions tt WHERE $amountWhere)',
      );
    }
    return clauses.join(' AND ');
  }
}


/// Preview of an SMS file import, before anything is written.
class SmsImportPreview {
  const SmsImportPreview({
    required this.total,
    required this.fresh,
    required this.duplicates,
    required this.inbound,
    required this.outbound,
    required this.senders,
    this.earliest,
    this.latest,
  });

  final int total;
  final int fresh;
  final int duplicates;
  final int inbound;
  final int outbound;
  final int senders;
  final int? earliest;
  final int? latest;
}

/// What an SMS import actually did.
class SmsImportResult {
  const SmsImportResult({
    required this.imported,
    required this.skipped,
    required this.failed,
    required this.transactionsAdded,
    required this.remindersAdded,
    required this.codesAdded,
  });

  final int imported;
  final int skipped;
  final int failed;
  final int transactionsAdded;
  final int remindersAdded;
  final int codesAdded;
}
