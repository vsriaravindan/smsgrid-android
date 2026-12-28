package app.smsgrid.smsgrid

/**
 * The WHERE clause for a paged read of Android's SMS provider.
 *
 * Kept out of MainActivity so the paging rules can be unit-tested on a machine
 * with no phone: a sweep of a mailbox larger than one page asks for the next page
 * with [beforeDate]/[beforeId], and an incremental sweep asks for everything
 * newer than [since].
 *
 * Keyset paging is on `(date, _id)` rather than `date` alone: several messages
 * can share a timestamp (a bank debit and its card confirmation, a burst from
 * one sender), and a date-only cursor would drop the rows that straddle a page
 * boundary.
 */
object SmsQuery {

    /**
     * Returns `selection to selectionArgs` for the provider query, or
     * `null to null` when the whole folder is wanted.
     */
    fun selection(
        since: Long?,
        beforeDate: Long?,
        beforeId: Long?,
    ): Pair<String?, Array<String>?> {
        val clauses = ArrayList<String>()
        val args = ArrayList<String>()
        if (since != null) {
            clauses.add("date > ?")
            args.add(since.toString())
        }
        if (beforeDate != null) {
            if (beforeId != null) {
                clauses.add("(date < ? OR (date = ? AND _id < ?))")
                args.add(beforeDate.toString())
                args.add(beforeDate.toString())
                args.add(beforeId.toString())
            } else {
                clauses.add("date < ?")
                args.add(beforeDate.toString())
            }
        }
        return if (clauses.isEmpty()) {
            null to null
        } else {
            clauses.joinToString(" AND ") to args.toTypedArray()
        }
    }
}
