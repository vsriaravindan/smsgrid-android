package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.provider.Telephony

/**
 * Actions on a message notification: "Mark as read", swipe-to-dismiss, and the
 * OTP card's explicit "Delete" (which removes that one SMS from SMSGrid and,
 * when SMSGrid is the default SMS app, from the phone's inbox too).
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
                cancelCards(context, notificationId, sender)
                Notifier.clearThreadHistory(context, sender)
                notifyIfChanged(context, marked > 0)
            }
            ACTION_DELETE_OTP -> {
                val date = intent.getLongExtra(EXTRA_DATE, 0L)
                val body = intent.getStringExtra(EXTRA_BODY).orEmpty()
                val code = intent.getStringExtra(EXTRA_CODE).orEmpty()
                val removed = deleteMessage(context, sender, date, body, code)
                PendingSmsStore.removeMatching(context, sender, body, date)
                cancelCards(context, notificationId, sender)
                Notifier.clearThreadHistory(context, sender)
                notifyIfChanged(context, removed > 0)
            }
            ACTION_DISMISSED -> {
                try {
                    val manager = context.getSystemService(NotificationManager::class.java)
                    manager?.cancel(notificationId)
                    manager?.cancel(Notifier.otpConversationId(sender))
                } catch (_: Exception) {
                }
                Notifier.clearThreadHistory(context, sender)
            }
        }
    }

    private fun cancelCards(context: Context, notificationId: Int, sender: String) {
        try {
            val manager = context.getSystemService(NotificationManager::class.java)
            manager?.cancel(notificationId)
            manager?.cancel(Notifier.conversationId(sender))
            manager?.cancel(Notifier.otpConversationId(sender))
        } catch (_: Exception) {
        }
    }

    private fun notifyIfChanged(context: Context, changed: Boolean) {
        if (!changed) return
        try {
            context.sendBroadcast(Intent(ACTION_DATA_CHANGED).setPackage(context.packageName))
        } catch (_: Exception) {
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

    /**
     * Delete one OTP SMS (sender + body within 2s of the notification's date).
     * Local row is soft-deleted so a sync cannot resurrect it; the provider row
     * is removed only when SMSGrid holds the default-SMS role (best-effort).
     */
    private fun deleteMessage(
        context: Context,
        sender: String,
        date: Long,
        body: String,
        code: String,
    ): Int {
        var changed = 0
        val file = context.getDatabasePath("smsgrid.db")
        if (file.exists()) {
            try {
                val db = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
                db.use { d ->
                    try {
                        d.execSQL("PRAGMA busy_timeout = 3000")
                    } catch (_: Exception) {
                    }
                    val values = ContentValues().apply { put("deleted", 1) }
                    if (body.isNotBlank()) {
                        changed += d.update(
                            "messages",
                            values,
                            "sender = ? AND body = ? AND ABS(received_at - ?) <= 2000",
                            arrayOf(sender, body, date.toString()),
                        )
                    }
                    if (changed == 0 && code.isNotBlank()) {
                        changed += d.update(
                            "messages",
                            values,
                            "sender = ? AND body LIKE ? AND ABS(received_at - ?) <= 5000",
                            arrayOf(sender, "%$code%", date.toString()),
                        )
                    }
                }
            } catch (_: Exception) {
            }
        }
        try {
            if (Telephony.Sms.getDefaultSmsPackage(context) == context.packageName) {
                val selection = if (body.isNotBlank()) {
                    "address = ? AND body = ? AND date BETWEEN ? AND ?"
                } else {
                    "address = ? AND body LIKE ? AND date BETWEEN ? AND ?"
                }
                val args = arrayOf(
                    sender,
                    if (body.isNotBlank()) body else "%$code%",
                    (date - 5000).toString(),
                    (date + 5000).toString(),
                )
                val removed = context.contentResolver.delete(
                    Uri.parse("content://sms/inbox"),
                    selection,
                    args,
                )
                if (removed > 0) changed += removed
            }
        } catch (_: Exception) {
            // Not default, or provider refused: local hide still happened.
        }
        return changed
    }

    companion object {
        const val ACTION_MARK_READ = "app.smsgrid.message.MARK_READ"
        const val ACTION_DISMISSED = "app.smsgrid.message.DISMISSED"
        const val ACTION_DELETE_OTP = "app.smsgrid.message.DELETE_OTP"
        const val EXTRA_SENDER = "sender"
        const val EXTRA_NOTIFICATION_ID = "notification_id"
        const val EXTRA_DATE = "date"
        const val EXTRA_BODY = "body"
        const val EXTRA_CODE = "code"
    }
}
