/// Shared row-grouping helper and the overdue grace window.
///
/// The inbox used to have a "smart order" ranking (tiers, scores, persisted
/// `rank_tier`). The owner asked for it to be removed entirely: the inbox is
/// strictly newest-first, grouped by calendar day, and runs of consecutive
/// messages from one sender are still collapsed. The reminders screen shares
/// [kOverdueGraceMs] so a late bill is treated the same on Due and in the list.
library;

/// How long a missed due date keeps its own "overdue" standing.
const int kOverdueGraceMs = 10 * 24 * 60 * 60 * 1000;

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
