/// The inbox ordering algorithm.
///
/// An SMS inbox has two kinds of order and they are not the same thing:
///
///  * **Chronological** — newest first. Correct for a log, useless as a
///    to-do list: a live OTP from four minutes ago sits below forty marketing
///    blasts from this morning.
///  * **Ranked** — what needs the user *now*, first. This file is that order.
///
/// The order is a small number of named tiers, not a floating-point score.
/// A score is smooth and unexplainable; a tier is something the UI can put a
/// heading on and the user can disagree with. Everything inside a tier is
/// strictly newest-first, and the last tie-break is the row id, so the order is
/// a *total* order: the same inbox always renders identically, no matter what
/// the query planner does.
///
/// [rankTier] and [rankSql] are the same rule expressed twice — once in Dart so
/// it can be tested and explained, once in SQL so the database can index it.
/// `test/sort_test.dart` asserts they agree on every seeded message; if they
/// ever drift, that test fails rather than the inbox quietly reordering itself.
library;

/// Tier numbers, in display order. Lower sorts first.
///
/// The values are persisted in `messages.rank_tier`, so they are part of the
/// database contract: do not renumber them without a migration.
class RankTier {
  const RankTier._();

  /// The user pinned it. Pinned beats everything, including urgency, because
  /// pinning is an explicit statement about what matters.
  static const int pinned = 0;

  /// Needs action today: a live OTP, a bill due within [kCriticalHorizon],
  /// or a parcel arriving today.
  static const int critical = 1;

  /// Unread and ordinary.
  static const int unread = 3;

  /// Past its due date and still pending. Sits below what needs you *today* but
  /// above ordinary unread mail, because it is unfinished business.
  static const int overdue = 2;

  /// Read and ordinary.
  static const int normal = 4;

  /// Read marketing and read spam, older than [kNoiseAfter]. Still reachable,
  /// never competing for attention.
  static const int noise = 5;

  /// Number of tiers, for tests and for sizing UI section lists.
  static const int count = 6;

  static const List<int> all = <int>[pinned, critical, overdue, unread, normal, noise];
}

/// How far ahead a due date counts as "needs action today".
const int kCriticalHorizonMs = 24 * 60 * 60 * 1000;

/// How long a missed due date keeps its own "overdue" standing.
///
/// After this, a stale reminder stops shouting and joins ordinary mail: something
/// you ignored for two weeks is not more urgent than today's bill.
const int kOverdueGraceMs = 10 * 24 * 60 * 60 * 1000;

/// How old a read promotional or spam message has to be before it sinks.
const int kNoiseAfterMs = 7 * 24 * 60 * 60 * 1000;

const Map<int, String> kTierLabel = <int, String>{
  RankTier.pinned: 'Pinned',
  RankTier.critical: 'Needs you today',
  RankTier.overdue: 'Overdue',
  RankTier.unread: 'Unread',
  RankTier.normal: 'Earlier',
  RankTier.noise: 'Quiet',
};

const Map<int, String> kTierDescription = <int, String>{
  RankTier.pinned: 'Starred by you — always at the top.',
  RankTier.critical: 'A live code, a bill due within a day, or a parcel arriving today.',
  RankTier.overdue: 'Its date has passed and it is still pending.',
  RankTier.unread: 'Not read yet.',
  RankTier.normal: 'Read, nothing outstanding.',
  RankTier.noise: 'Read promotions and spam older than a week.',
};

/// Everything the ranking is allowed to look at.
///
/// Deliberately small: a ranking that reads a dozen inputs is a ranking nobody
/// can reason about. Note what is *absent* — sender name, message length, and
/// the classifier's confidence. None of them say anything about whether the
/// user needs to act, and letting them in is how a sort order becomes folklore.
class RankSignals {
  const RankSignals({
    required this.id,
    required this.receivedAt,
    required this.read,
    required this.starred,
    required this.category,
    this.codeExpiresAt,
    this.codeUsed = false,
    this.reminderDueAt,
    this.reminderPending = false,
    this.parcelOutForDelivery = false,
  });

  final int id;
  final int receivedAt;
  final bool read;
  final bool starred;
  final String category;

  /// Expiry of the newest extracted code on this message, if any.
  final int? codeExpiresAt;

  /// True once every code on the message is used. A used code is not urgent.
  final bool codeUsed;

  /// Due date of the earliest *pending* reminder attached to this message.
  final int? reminderDueAt;
  final bool reminderPending;

  /// A courier says it is arriving today.
  final bool parcelOutForDelivery;

  bool get isMarketing => category == 'promotion' || category == 'spam';
}

/// How long an "out for delivery" alert stays worth a place at the top.
///
/// A courier's "out for delivery" is a claim about *today*. The owner's corpus
/// still holds three of them 178, 179 and 205 days after the message arrived,
/// and every one of them ranked `critical` forever — so a stale parcel from June
/// outranked a live OTP, which is the opposite of what the tier is for. Two days
/// is generous enough to survive a late-evening scan and the following morning.
const int kParcelLiveMs = 2 * 24 * 60 * 60 * 1000;

/// True when a message carries a code the user could still type in.
bool hasLiveCode(RankSignals s, int nowMs) {
  final int? expires = s.codeExpiresAt;
  if (expires == null || s.codeUsed) return false;
  return expires > nowMs;
}

/// True when something on this message wants attention within [horizonMs].
bool isCritical(RankSignals s, int nowMs) {
  if (hasLiveCode(s, nowMs)) return true;
  final int? due = s.reminderDueAt;
  // A due date in the past belongs to the overdue tier, not here; and one that is
  // long past has stopped being urgent at all.
  if (s.reminderPending && due != null && due > nowMs &&
      due <= nowMs + kCriticalHorizonMs) {
    return true;
  }
  // A parcel only counts while the courier's claim is still about today. See
  // [kParcelLiveMs]: an unbounded "out for delivery" held the top tier for
  // months and pushed live codes below it.
  if (s.parcelOutForDelivery && s.receivedAt > nowMs - kParcelLiveMs) return true;
  return false;
}

/// True when a pending reminder is past its date but still recent enough to rank.
bool isOverdue(RankSignals s, int nowMs) {
  final int? due = s.reminderDueAt;
  if (!s.reminderPending || due == null) return false;
  return due < nowMs && due >= nowMs - kOverdueGraceMs;
}

/// The tier this message belongs to right now.
///
/// Order of the checks *is* the policy, and it is read top to bottom:
/// pinned, then what needs action, then what is unread, then what is merely
/// old marketing.
int rankTier(RankSignals s, int nowMs) {
  if (s.starred) return RankTier.pinned;
  if (isCritical(s, nowMs)) return RankTier.critical;
  if (isOverdue(s, nowMs)) return RankTier.overdue;
  if (!s.read) return RankTier.unread;
  if (s.isMarketing && s.receivedAt < nowMs - kNoiseAfterMs) return RankTier.noise;
  return RankTier.normal;
}

/// A human sentence for why this message is where it is.
String explainRank(RankSignals s, int nowMs) {
  final int tier = rankTier(s, nowMs);
  switch (tier) {
    case RankTier.pinned:
      return 'You starred this, so it stays at the top.';
    case RankTier.critical:
      if (hasLiveCode(s, nowMs)) return 'The one-time code on this message is still valid.';
      if (s.parcelOutForDelivery) return 'The courier says this parcel arrives today.';
      final int? due = s.reminderDueAt;
      if (due == null) return kTierDescription[tier]!;
      if (due <= nowMs) return 'The due date on this passed — mark it done or snooze it.';
      return 'Due within a day.';
    case RankTier.unread:
      return 'Unread, nothing outstanding.';
    case RankTier.noise:
      return 'Read marketing older than a week — parked at the bottom.';
    default:
      return 'Read, nothing outstanding.';
  }
}

/// Total order comparison. Ties inside a tier fall back to recency and then id.
///
/// Returning 0 only for identical `(tier, receivedAt, id)` is what makes the
/// list stable across reloads; a comparator that returns 0 for genuinely
/// different rows is how a list appears to shuffle itself.
int compareRank(RankSignals a, RankSignals b, int nowMs) {
  final int ta = rankTier(a, nowMs);
  final int tb = rankTier(b, nowMs);
  if (ta != tb) return ta.compareTo(tb);
  if (a.receivedAt != b.receivedAt) return b.receivedAt.compareTo(a.receivedAt);
  return b.id.compareTo(a.id);
}

/// The same rule as [rankTier], expressed for SQLite, so the ranking can be a
/// stored column instead of a per-query sort.
///
/// The expression yields the tier for a row of `messages` and binds three
/// parameters, all of them the same clock: sqflite binds `?` positionally, so a
/// value used in three places is supplied three times. The horizon and the noise
/// age are interpolated as integers because they are compile-time constants, not
/// user input.
///
/// Every correlated subquery also asserts the message is live. A hidden or blocked
/// row is filtered out of every list, so its tier is never displayed — but tying the
/// two together here means a hidden message can never hold the "needs you today"
/// tier that `criticalCount()` counts, which is the one place the tier is read
/// without the list's own filter. [rankTier] has no notion of hidden, so this tier
/// is only comparable to it for live rows; the parity test seeds only live ones.
///
/// `test/sort_test.dart` evaluates this SQL and [rankTier] over the same rows and
/// fails if the two disagree. That test is the only thing keeping the two
/// encodings honest, so it runs against every seeded message rather than a
/// hand-picked handful.
String get rankSql {
  return '''
  CASE
    WHEN messages.starred = 1 THEN ${RankTier.pinned}
    WHEN EXISTS (
      SELECT 1 FROM codes c
       WHERE c.message_id = messages.id AND c.used = 0 AND c.expires_at > ?
         AND messages.deleted = 0 AND messages.blocked = 0
    ) THEN ${RankTier.critical}
    WHEN EXISTS (
      SELECT 1 FROM reminders r
       WHERE r.message_id = messages.id AND r.status = 'pending'
         AND r.due_at IS NOT NULL
         AND messages.deleted = 0 AND messages.blocked = 0
         -- In the future and within the horizon. A past date belongs to the
         -- overdue tier below, which expires; otherwise an ancient reminder
         -- outranks today's bill forever.
         AND r.due_at > ? AND r.due_at <= ? + $kCriticalHorizonMs
    ) THEN ${RankTier.critical}
    WHEN EXISTS (
      SELECT 1 FROM deliveries d
       WHERE d.message_id = messages.id AND d.status = 'out_for_delivery'
         AND messages.deleted = 0 AND messages.blocked = 0
         -- A courier's "out for delivery" is a claim about today. Without the age
         -- bound a parcel from five months ago kept the top tier forever and
         -- outranked a live code. See kParcelLiveMs.
         AND messages.received_at > ? - $kParcelLiveMs
    ) THEN ${RankTier.critical}
    WHEN EXISTS (
      SELECT 1 FROM reminders r
       WHERE r.message_id = messages.id AND r.status = 'pending'
         AND r.due_at IS NOT NULL
         AND messages.deleted = 0 AND messages.blocked = 0
         AND r.due_at < ? AND r.due_at >= ? - $kOverdueGraceMs
    ) THEN ${RankTier.overdue}
    WHEN messages.read = 0 THEN ${RankTier.unread}
    WHEN messages.category IN ('promotion', 'spam')
     AND messages.received_at < ? - $kNoiseAfterMs THEN ${RankTier.noise}
    ELSE ${RankTier.normal}
  END''';
}

/// Runs of consecutive rows from one sender, collapsed.
///
/// Returns groups where each group is a list of rows: the first entry is the
/// newest message of the run and is rendered in full, the rest are folded behind
/// it. A run of one stays a plain row.
///
/// Only *consecutive* rows are grouped. Two messages from a sender either side of
/// an unrelated one are not a conversation, and merging them would make the list
/// shuffle as new mail arrives.
List<List<Map<String, Object?>>> groupRunsBySender(
  List<Map<String, Object?>> rows,
) {
  final List<List<Map<String, Object?>>> out = <List<Map<String, Object?>>>[];
  int i = 0;
  while (i < rows.length) {
    final String sender = '${rows[i]['sender'] ?? ''}';
    int j = i + 1;
    while (j < rows.length && '${rows[j]['sender'] ?? ''}' == sender) {
      j++;
    }
    out.add(<Map<String, Object?>>[...rows.sublist(i, j)]);
    i = j;
  }
  return out;
}
