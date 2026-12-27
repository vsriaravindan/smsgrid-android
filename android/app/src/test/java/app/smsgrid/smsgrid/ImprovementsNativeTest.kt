package app.smsgrid.smsgrid

import android.app.AlarmManager
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [35])
class ImprovementsNativeTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()

    @Test
    fun pendingStore_keepsArrivalsAcrossDrainCalls() {
        PendingSmsStore.append(context, "s1", "VM-HDFCBK", "Rs 100 debited", 111L)
        PendingSmsStore.append(context, "s2", "VM-ICICIB", "Rs 200 debited", 222L)
        assertTrue(PendingSmsStore.hasItems(context))
        val first = PendingSmsStore.drain(context)
        assertEquals(2, first.size)
        assertEquals("s1", first.first()["id"])
        assertEquals("Rs 100 debited", first.first()["body"])
        assertTrue(!PendingSmsStore.hasItems(context))
    }

    @Test
    fun backupReminder_schedules_and_posts_a_notification() {
        val at = System.currentTimeMillis() - 1000
        BackupReminder.schedule(context, at)
        assertEquals(at, BackupReminder.stored(context))
        val am = context.getSystemService(AlarmManager::class.java)
        assertTrue(RobolectricShadows.scheduledAlarms(am) >= 1)

        // Fire the receiver as the system would.
        BackupReminderReceiver().onReceive(context, Intent(context, BackupReminderReceiver::class.java))
        val nm = context.getSystemService(NotificationManager::class.java)
        assertTrue(RobolectricShadows.activeNotifications(nm) >= 1)
        assertEquals(null, BackupReminder.stored(context))
    }

    @Test
    fun reminderNotification_carries_done_and_snooze_actions() {
        ReminderScheduler.notify(
            context,
            ReminderAlarm(42, System.currentTimeMillis() + 1000, "SBI bill", "Due 18 Dec"),
        )
        val nm = context.getSystemService(NotificationManager::class.java)
        val posted = RobolectricShadows.single(nm)
        assertEquals(2, posted.actions.size)
        assertEquals("Mark done", posted.actions[0].title)
        assertEquals("Snooze 1 day", posted.actions[1].title)
    }

    @Test
    fun reminderAction_done_marks_the_row_done_in_sqlite() {
        val db = createReminderDb()
        val id = insertReminder(db)
        db.close()

        val intent = Intent(context, ReminderActionReceiver::class.java).apply {
            action = ReminderActionReceiver.ACTION_DONE
            putExtra(ReminderScheduler.EXTRA_ID, id)
        }
        ReminderActionReceiver().onReceive(context, intent)

        val check = SQLiteDatabase.openDatabase(
            context.getDatabasePath("smsgrid.db").path, null, SQLiteDatabase.OPEN_READONLY
        )
        check.rawQuery("SELECT status FROM reminders WHERE id = ?", arrayOf(id.toString())).use { c ->
            assertTrue(c.moveToFirst())
            assertEquals("done", c.getString(0))
        }
        check.close()
    }

    @Test
    fun reminderAction_snooze_moves_notify_at_and_rearms() {
        val db = createReminderDb()
        val id = insertReminder(db)
        db.close()
        ReminderScheduler.sync(
            context,
            listOf(ReminderAlarm(id, System.currentTimeMillis() + 1000, "SBI bill", "Due 18 Dec")),
        )
        val intent = Intent(context, ReminderActionReceiver::class.java).apply {
            action = ReminderActionReceiver.ACTION_SNOOZE
            putExtra(ReminderScheduler.EXTRA_ID, id)
            putExtra(ReminderActionReceiver.EXTRA_TITLE, "SBI bill")
            putExtra(ReminderActionReceiver.EXTRA_BODY, "Due 18 Dec")
        }
        ReminderActionReceiver().onReceive(context, intent)
        val stored = ReminderScheduler.stored(context).first { it.id == id }
        assertTrue(stored.at > System.currentTimeMillis() + 23 * 3_600_000)
        assertNotNull(stored.title)
    }

    @Test
    fun simLabels_assign_stable_slots() {
        assertEquals("SIM 1", SimLabels.labelFor(context, 7))
        assertEquals("SIM 2", SimLabels.labelFor(context, 3))
        assertEquals("SIM 1", SimLabels.labelFor(context, 7))
    }

    private fun createReminderDb(): SQLiteDatabase {
        val file = context.getDatabasePath("smsgrid.db")
        file.parentFile?.mkdirs()
        if (file.exists()) file.delete()
        val db = SQLiteDatabase.openOrCreateDatabase(file, null)
        db.execSQL(
            """CREATE TABLE reminders (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                message_id INTEGER NOT NULL,
                kind TEXT,
                title TEXT,
                due_at INTEGER,
                amount REAL,
                status TEXT NOT NULL DEFAULT 'pending',
                notes TEXT,
                created_at INTEGER,
                notify_at INTEGER,
                paid_at INTEGER
            )"""
        )
        return db
    }

    private fun insertReminder(db: SQLiteDatabase): Int {
        val values = android.content.ContentValues().apply {
            put("message_id", 0)
            put("kind", "custom")
            put("title", "SBI bill")
            put("due_at", System.currentTimeMillis() + 86_400_000L)
            put("status", "pending")
            put("created_at", System.currentTimeMillis())
            put("notify_at", System.currentTimeMillis() + 3_600_000L)
        }
        return db.insert("reminders", null, values).toInt()
    }
}
