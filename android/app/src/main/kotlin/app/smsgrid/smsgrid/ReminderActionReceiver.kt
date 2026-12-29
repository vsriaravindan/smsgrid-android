package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase

/**
 * "Done" and "Snooze" actions on a reminder notification.
 *
 * The notification is posted by native code with the app closed, so the tap has
 * to work without booting Flutter. The reminders table is plain SQLite and the
 * only columns touched are `status`, `paid_at` and `notify_at`; the next app
 * launch runs the ordinary sync, which re-arms everything from the store.
 * Every write is best-effort and guarded: a database that is mid-upgrade or a
 * missing table must dismiss the notification, never crash the receiver.
 */
class ReminderActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra(ReminderScheduler.EXTRA_ID, -1)
        if (id < 0) return
        val manager = context.getSystemService(NotificationManager::class.java)
        val action = intent.action
        val title = intent.getStringExtra(EXTRA_TITLE) ?: "Reminder"
        val body = intent.getStringExtra(EXTRA_BODY) ?: "Due now"
        try {
            when (action) {
                ACTION_DONE -> {
                    markDone(context, id)
                    manager?.cancel(ReminderScheduler.reminderNotificationId(id))
                    notifyDataChanged(context)
                }
                ACTION_SNOOZE -> {
                    val now = System.currentTimeMillis()
                    val until = now + SNOOZE_MS
                    snooze(context, id, until)
                    ReminderScheduler.rescheduleOne(context, id, until, title, body)
                    manager?.cancel(ReminderScheduler.reminderNotificationId(id))
                    notifyDataChanged(context)
                }
            }
        } catch (e: Exception) {
            // The notification is gone either way; the next app open reconciles.
            try {
                android.util.Log.w("SMSGrid", "reminder action failed", e)
            } catch (_: Exception) {
            }
        }
    }

    private fun db(context: Context): SQLiteDatabase? {
        val file = context.getDatabasePath("smsgrid.db")
        if (!file.exists()) return null
        val db = SQLiteDatabase.openDatabase(
            file.path,
            null,
            SQLiteDatabase.OPEN_READWRITE,
        )
        // Another engine (foreground or background Flutter) may be writing at
        // this instant; wait for the lock instead of failing the action.
        try {
            db.execSQL("PRAGMA busy_timeout = 3000")
        } catch (_: Exception) {
        }
        return db
    }

    /// Tell the running app the rows changed, so kept-alive tabs reload at once.
    private fun notifyDataChanged(context: Context) {
        try {
            context.sendBroadcast(
                Intent(ACTION_DATA_CHANGED).setPackage(context.packageName)
            )
        } catch (_: Exception) {
        }
    }

    private fun markDone(context: Context, id: Int) {
        db(context)?.use { db ->
            db.execSQL(
                "UPDATE reminders SET status = 'done', paid_at = ? WHERE id = ? AND status = 'pending'",
                arrayOf<Any>(System.currentTimeMillis(), id),
            )
        }
    }

    private fun snooze(context: Context, id: Int, until: Long) {
        db(context)?.use { db ->
            db.execSQL(
                "UPDATE reminders SET notify_at = ? WHERE id = ? AND status = 'pending'",
                arrayOf<Any>(until, id),
            )
        }
    }

    companion object {
        const val ACTION_DONE = "app.smsgrid.reminder.DONE"
        const val ACTION_SNOOZE = "app.smsgrid.reminder.SNOOZE"
        const val EXTRA_TITLE = "title"
        const val EXTRA_BODY = "body"
        const val SNOOZE_MS = 24 * 60 * 60 * 1000L
    }
}
