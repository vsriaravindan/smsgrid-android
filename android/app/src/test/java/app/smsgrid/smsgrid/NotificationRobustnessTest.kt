package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import java.io.File

/**
 * Robustness pinned against the reference SMS app (Fossify Messages) and against
 * the ID-collision / stale-card classes of bug:
 *  - message cards carry "Mark as read" and a delete intent (Fossify parity);
 *  - message, reminder and OTP notifications live in separate id namespaces;
 *  - "Mark as read" updates SQLite and cancels only that conversation's card;
 *  - dismissing or cancelling a card forgets its bundled history;
 *  - stored alarms keep every field (sender included) across a reschedule.
 */
@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [35])
class NotificationRobustnessTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val nm: NotificationManager get() = context.getSystemService(NotificationManager::class.java)

    @org.junit.Before
    fun grantNotifications() {
        shadowOf(context as android.app.Application)
            .grantPermissions(android.Manifest.permission.POST_NOTIFICATIONS)
    }

    @Test
    fun messageCard_hasMarkAsReadActionAndDeleteIntent() {
        Notifier.message(context, "VM-HDFCBK", "Rs 500 debited", System.currentTimeMillis())
        val posted = RobolectricShadows.single(nm)
        val titles = posted.actions.map { it.title.toString() }
        assertTrue("Mark as read action missing", titles.contains("Mark as read"))
        assertNotNull("swipe-away must clear the conversation history", posted.deleteIntent)
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
    }

    @Test
    fun notificationIds_areNamespacedPerKind_soRowsWithTheSameIdCannotOverwriteEachOther() {
        // Code row 42 and reminder row 42 are independent tables; before the
        // namespaces, posting one replaced the other's card.
        val future = System.currentTimeMillis() + 60_000
        ReminderScheduler.notify(
            context,
            ReminderAlarm(42, future, "SBI bill", "Due tomorrow"),
            ReminderScheduler.CHANNEL_ID,
        )
        ReminderScheduler.showNow(
            context,
            42,
            "Code from HDFC",
            "482913 · valid for 5 min",
            ReminderScheduler.OTP_CHANNEL_ID,
            "482913",
            future,
        )
        Notifier.message(context, "VM-HDFCBK", "Hello", System.currentTimeMillis())

        assertEquals(3, RobolectricShadows.activeNotifications(nm))
        val ids = setOf(
            ReminderScheduler.reminderNotificationId(42),
            ReminderScheduler.otpNotificationId(42),
            Notifier.conversationId("VM-HDFCBK"),
        )
        assertEquals("namespaces must be disjoint", 3, ids.size)
        assertTrue(ids.all { it > 0 })
    }

    @Test
    fun markAsReadReceiver_marksSenderRowsRead_andCancelsOnlyThatCard() {
        insertMessageDb()
        val now = System.currentTimeMillis()
        Notifier.message(context, "+919876501234", "Hi", now)
        Notifier.message(context, "VM-HDFCBK", "Rs 500 debited", now)
        assertEquals(2, RobolectricShadows.activeNotifications(nm))

        val intent = Intent(context, MessageActionReceiver::class.java).apply {
            action = MessageActionReceiver.ACTION_MARK_READ
            putExtra(MessageActionReceiver.EXTRA_SENDER, "+919876501234")
            putExtra(MessageActionReceiver.EXTRA_NOTIFICATION_ID, Notifier.conversationId("+919876501234"))
        }
        MessageActionReceiver().onReceive(context, intent)

        // That sender's row is read; the other sender's row is untouched.
        val db = SQLiteDatabase.openDatabase(
            context.getDatabasePath("smsgrid.db").path, null, SQLiteDatabase.OPEN_READONLY
        )
        db.rawQuery("SELECT sender, read FROM messages ORDER BY id", null).use { c ->
            assertTrue(c.moveToFirst())
            assertEquals("+919876501234", c.getString(0))
            assertEquals(1, c.getInt(1))
            assertTrue(c.moveToNext())
            assertEquals("VM-HDFCBK", c.getString(0))
            assertEquals(0, c.getInt(1))
        }
        db.close()

        // Only the marked conversation card is gone; the app is told to reload.
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        val card = RobolectricShadows.single(nm)
        assertTrue(
            "only the unread sender's card should remain: ${card.extras.getString("android.title")}",
            card.extras.getString("android.title").orEmpty().startsWith("VM-HDFCBK"),
        )
        val broadcasts = shadowOf(context as android.app.Application).broadcastIntents
        assertTrue(broadcasts.any { it.action == "app.smsgrid.DATA_CHANGED" })
    }

    @Test
    fun cancelledConversation_forgetsHistory_soTheNextMessageStartsFresh() {
        val now = System.currentTimeMillis()
        Notifier.message(context, "VM-HDFCBK", "First", now - 1000)
        Notifier.message(context, "VM-HDFCBK", "Second", now)
        assertEquals(2, historySize())

        Notifier.cancelConversation(context, "VM-HDFCBK")

        assertEquals(0, RobolectricShadows.activeNotifications(nm))
        Notifier.message(context, "VM-HDFCBK", "Third", now + 1000)
        val posted = RobolectricShadows.single(nm)
        val messages = posted.extras.getParcelableArray("android.messages")
        assertNotNull(messages)
        assertEquals("history must not leak across a cleared card", 1, messages!!.size)
    }

    @Test
    fun reminderAlarm_roundTripsSenderAndCode() {
        val at = System.currentTimeMillis() + 3_600_000
        ReminderScheduler.sync(
            context,
            listOf(
                ReminderAlarm(
                    id = 5,
                    at = at,
                    title = "Code from bank",
                    body = "123456",
                    code = "123456",
                    expiresAt = at,
                    sender = "VM-HDFCBK",
                )
            ),
        )
        val stored = ReminderScheduler.stored(context).single()
        assertEquals("VM-HDFCBK", stored.sender)
        assertEquals("123456", stored.code)
        assertEquals(at, stored.expiresAt)
    }

    @Test
    fun reminderDoneAction_cancelsTheNamespacedCard_andBroadcastsDataChanged() {
        insertMessageDb()
        val db = context.getDatabasePath("smsgrid.db")
        SQLiteDatabase.openDatabase(db.path, null, SQLiteDatabase.OPEN_READWRITE).use { d ->
            d.execSQL("CREATE TABLE reminders (id INTEGER PRIMARY KEY, status TEXT, paid_at INTEGER, notify_at INTEGER)")
            d.execSQL("INSERT INTO reminders (id, status) VALUES (9, 'pending')")
        }
        ReminderScheduler.notify(
            context,
            ReminderAlarm(9, System.currentTimeMillis() + 60_000, "SBI bill", "Due tomorrow"),
            ReminderScheduler.CHANNEL_ID,
        )
        assertEquals(1, RobolectricShadows.activeNotifications(nm))

        val intent = Intent(context, ReminderActionReceiver::class.java).apply {
            action = ReminderActionReceiver.ACTION_DONE
            putExtra(ReminderScheduler.EXTRA_ID, 9)
            putExtra(ReminderActionReceiver.EXTRA_TITLE, "SBI bill")
            putExtra(ReminderActionReceiver.EXTRA_BODY, "Due tomorrow")
        }
        ReminderActionReceiver().onReceive(context, intent)

        assertEquals(0, RobolectricShadows.activeNotifications(nm))
        val broadcasts = shadowOf(context as android.app.Application).broadcastIntents
        assertTrue(broadcasts.any { it.action == "app.smsgrid.DATA_CHANGED" })
        assertNull(ReminderScheduler.stored(context).firstOrNull { it.id == 9 })
    }

    private fun historySize(): Int {
        val prefs = context.getSharedPreferences("smsgrid_notify_threads", Context.MODE_PRIVATE)
        val raw = prefs.getString("t_" + "VM-HDFCBK".hashCode(), "[]") ?: "[]"
        return org.json.JSONArray(raw).length()
    }

    private fun insertMessageDb() {
        val file: File = context.getDatabasePath("smsgrid.db")
        file.parentFile?.mkdirs()
        if (file.exists()) file.delete()
        SQLiteDatabase.openOrCreateDatabase(file, null).use { d ->
            d.execSQL("CREATE TABLE messages (id INTEGER PRIMARY KEY AUTOINCREMENT, sender TEXT, received_at INTEGER, read INTEGER DEFAULT 0)")
            d.execSQL("INSERT INTO messages (sender, received_at, read) VALUES ('+919876501234', 100, 0)")
            d.execSQL("INSERT INTO messages (sender, received_at, read) VALUES ('VM-HDFCBK', 200, 0)")
            d.execSQL("INSERT INTO messages (sender, received_at, read) VALUES ('+919876501234', 300, 1)")
        }
    }
}
