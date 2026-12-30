package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase

/**
 * Actions on a message notification: "Mark as read" and swipe-to-dismiss.
 *
 * Mirrors what Fossify Messages does in its MarkAsReadReceiver: clear the
 * conversation's unread rows in SQLite and cancel the card, without booting
 * Flutter just to dismiss a notification. The active app is told over
 * [ACTION_DATA_CHANGED] so its lists and counters update at once.
 *
 * Best-effort throughout: a database that is mid-upgrade or missing must still
 * dismiss the notification, never crash the receiver.
 */
class MessageActionReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val sender = intent.getStringExtra(EXTRA_SENDER).orEmpty()
        if (sender.isBlank()) return
        val notificationId = intent.getIntExtra(
            EXTRA_NOTIFICATION_ID,
            Notifier.conversationId(sender),
        )
        when (intent.action) {
            ACTION_MARK_READ -> {
                val marked = markRead(context, sender)
                try {
                    val manager = context.getSystemService(NotificationManager::class.java)
                    manager?.cancel(notificationId)
                    manager?.cancel(Notifier.otpConversationId(sender))
                } catch (_: Exception) {
                }
                Notifier.clearThreadHistory(context, sender)
                if (marked > 0) {
                    try {
                        context.sendBroadcast(
                            Intent(ACTION_DATA_CHANGED).setPackage(context.packageName)
                        )
                    } catch (_: Exception) {
                    }
                }
            }
            ACTION_DISMISSED -> {
                try {
                    context.getSystemService(NotificationManager::class.java)?.cancel(notificationId)
                } catch (_: Exception) {
                }
                Notifier.clearThreadHistory(context, sender)
            }
        }
    }

    /** Mark every unread message from [sender] read; returns rows changed. */
    private fun markRead(context: Context, sender: String): Int {
        val file = context.getDatabasePath("smsgrid.db")
        if (!file.exists()) return 0
        var db: SQLiteDatabase? = null
        return try {
            db = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
            try {
                db.execSQL("PRAGMA busy_timeout = 3000")
            } catch (_: Exception) {
            }
            val values = ContentValues().apply { put("read", 1) }
            db.update("messages", values, "sender = ? AND read = 0", arrayOf(sender))
        } catch (_: Exception) {
            0
        } finally {
            try {
                db?.close()
            } catch (_: Exception) {
            }
        }
    }

    companion object {
        const val ACTION_MARK_READ = "app.smsgrid.message.MARK_READ"
        const val ACTION_DISMISSED = "app.smsgrid.message.DISMISSED"
        const val EXTRA_SENDER = "sender"
        const val EXTRA_NOTIFICATION_ID = "notification_id"
    }
}
