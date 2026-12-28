package app.smsgrid.smsgrid

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Selection rules for a paged SMS-provider read (see SmsQuery). */
class SmsQueryTest {

    @Test
    fun noCursor_selectsTheWholeFolder() {
        val (selection, args) = SmsQuery.selection(since = null, beforeDate = null, beforeId = null)
        assertNull(selection)
        assertNull(args)
    }

    @Test
    fun sinceOnly_selectsStrictlyNewerRows() {
        val (selection, args) = SmsQuery.selection(since = 500L, beforeDate = null, beforeId = null)
        assertEquals("date > ?", selection)
        assertArrayEquals(arrayOf("500"), args)
    }

    @Test
    fun beforeWithoutId_selectsStrictlyOlderRows() {
        val (selection, args) = SmsQuery.selection(since = null, beforeDate = 1000L, beforeId = null)
        assertEquals("date < ?", selection)
        assertArrayEquals(arrayOf("1000"), args)
    }

    @Test
    fun beforeWithId_breaksTimestampTiesByRowId() {
        val (selection, args) = SmsQuery.selection(since = null, beforeDate = 1000L, beforeId = 42L)
        assertEquals("(date < ? OR (date = ? AND _id < ?))", selection)
        assertArrayEquals(arrayOf("1000", "1000", "42"), args)
    }

    @Test
    fun sinceAndBefore_combineWithAnd() {
        val (selection, args) = SmsQuery.selection(since = 500L, beforeDate = 1000L, beforeId = 42L)
        assertEquals("date > ? AND (date < ? OR (date = ? AND _id < ?))", selection)
        assertArrayEquals(arrayOf("500", "1000", "1000", "42"), args)
    }
}
