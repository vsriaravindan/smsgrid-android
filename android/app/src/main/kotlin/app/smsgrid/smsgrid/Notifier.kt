package app.smsgrid.smsgrid

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/**
 * Posts a notification for an arriving message, from the receiver itself.
 *
 * This is the part that makes notifications actually work. The receiver runs
 * whether or not the app is open — often the app is closed, which is precisely
 * when a notification matters — so anything that only runs inside the Flutter
 * engine can never alert for a message that arrives in the background.
 *
 * Everything here is best-effort: a notification that fails must never cost us
 * the message, which is already stored.
 */
object Notifier {

    private const val CHANNEL_MESSAGES = "smsgrid_messages"
    private const val PREFS = "smsgrid_flutter"
    private const val KEY_ENABLED = "notifications_enabled"

    /// Extras carried by a notification's tap intent so the app opens that
    /// message instead of just the inbox.
    const val EXTRA_OPEN_SENDER = "smsgrid_open_sender"
    const val EXTRA_OPEN_DATE = "smsgrid_open_date"

    /// Recent messages per sender, so a second text from the same person updates
    /// one conversation notification instead of stacking another copy.
    private const val THREAD_PREFS = "smsgrid_notify_threads"
    private const val THREAD_MAX = 8
    private const val THREAD_TTL_MS = 24 * 60 * 60 * 1000L

    /// Same teal the app uses for its accent; tinting the icon and app name
    /// makes the alert read as SMSGrid at a glance in a crowded shade.
    private val ACCENT = Color.parseColor("#56E1E6")

    /** Channels are created once; creating an existing one is a no-op. */
    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return

        if (manager.getNotificationChannel(CHANNEL_MESSAGES) == null) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_MESSAGES,
                    "New messages",
                    // HIGH so it heads up: a message that waits silently under a
                    // stack of marketing is a message the user misses.
                    NotificationManager.IMPORTANCE_HIGH,
                ).apply {
                    description = "Alerts for messages as they arrive"
                    enableVibration(true)
                    lockscreenVisibility = Notification.VISIBILITY_PUBLIC
                }
            )
        }
        ReminderScheduler.ensureChannel(context)
        ReminderScheduler.ensureOtpChannel(context)
    }

    /** The app's own switch, mirrored natively so the receiver can honour it. */
    fun enabled(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_ENABLED, true)

    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putBoolean(KEY_ENABLED, enabled).apply()
    }

    private fun canPost(context: Context): Boolean {
        if (!enabled(context)) return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
    }

    /**
     * The instant alert for an arriving SMS, posted straight from the receiver
     * the moment Android hands it over — before any Flutter engine starts.
     *
     * The headless Dart engine still parses and stores the message, but it must
     * not alert again: waiting for that engine made SMSGrid lag 20-40 s behind
     * other apps (and look slower than the app it replaced). A quick native code
     * check adds the Copy code action right away.
     */
    fun notifyArrival(context: Context, sender: String, body: String, dateMs: Long) {
        if (!enabled(context)) return
        val code = OtpQuick.extract(body)
        val expiresAt = if (code.isNotEmpty()) {
            System.currentTimeMillis() + 10 * 60 * 1000L
        } else {
            0L
        }
        message(context, sender, body, dateMs, code, expiresAt)
    }

    /**
     * One conversation notification per sender, keyed by the sender so a second
     * text updates the same card instead of stacking another one. [code] is the
     * one-time code found in the message, when there is one: it adds a Copy code
     * action and shows the code in the action row's expanded text.
     */
    fun message(
        context: Context,
        sender: String,
        body: String,
        date: Long,
        code: String = "",
        expiresAt: Long = 0L,
        purpose: String = "",
    ) {
        if (!canPost(context)) return
        ensureChannels(context)

        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val who = sender.ifBlank { "Unknown sender" }
        val whenMs = if (date > 0) date else System.currentTimeMillis()

        // Fold this message into the sender's recent history, keeping the order
        // the messages arrived in and dropping anything from yesterday.
        val history = appendThreadMessage(context, who, body, whenMs)

        // One request code per sender conversation, so each PendingIntent keeps
        // its own sender/date extras instead of every card sharing request code 0
        // and whichever message updated last hijacking the tap.
        val id = conversationId(who)
        val open = PendingIntent.getActivity(
            context,
            id,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(EXTRA_OPEN_SENDER, sender)
                putExtra(EXTRA_OPEN_DATE, whenMs)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_MESSAGES)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

        val style = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            Notification.MessagingStyle(who).setConversationTitle(who).apply {
                for (item in history) {
                    addMessage(item.second, item.first, who)
                }
            }
        } else {
            null
        }

        builder
            .setContentTitle(who)
            .setContentText(body)
            .setSmallIcon(R.drawable.ic_stat_message)
            .setColor(ACCENT)
            .setWhen(whenMs)
            .setShowWhen(true)
            .setAutoCancel(true)
            .setContentIntent(open)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setPriority(Notification.PRIORITY_HIGH)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOnlyAlertOnce(false)

        if (style != null) {
            builder.style = style
        } else if (body.length > 120) {
            builder.style = Notification.BigTextStyle().bigText(body)
        }

        actionCopyCode(context, builder, context, id, code, expiresAt)
        addMessageActions(context, builder, sender, id)
        if (code.isNotBlank() && expiresAt > System.currentTimeMillis() &&
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
        ) {
            builder.setTimeoutAfter((expiresAt - System.currentTimeMillis()).coerceAtLeast(1000L))
        }

        try {
            // The old build posted one notification per message keyed by its
            // timestamp. Clearing that key on upgrade stops a stale copy of this
            // same message sitting beside the new conversation card.
            manager.cancel(stableId(sender, whenMs))
            manager.notify(id, builder.build())
        } catch (_: SecurityException) {
            // Permission revoked between the check and the post.
        }
    }

    /**
     * "Mark as read" (clears the sender's unread rows and the card, without
     * opening the app) and a delete intent that forgets the conversation
     * history when the card is swiped away. Both are the same things Fossify
     * Messages offers; an alert you can only open or ignore makes the owner
     * launch the app for a message they already read in the shade.
     */
    private fun addMessageActions(
        context: Context,
        builder: Notification.Builder,
        sender: String,
        notificationId: Int,
    ) {
        val markRead = Intent(context, MessageActionReceiver::class.java).apply {
            action = MessageActionReceiver.ACTION_MARK_READ
            putExtra(MessageActionReceiver.EXTRA_SENDER, sender)
            putExtra(MessageActionReceiver.EXTRA_NOTIFICATION_ID, notificationId)
        }
        builder.addAction(
            0,
            "Mark as read",
            PendingIntent.getBroadcast(
                context,
                notificationId,
                markRead,
                PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag(),
            ),
        )
        val dismissed = Intent(context, MessageActionReceiver::class.java).apply {
            action = MessageActionReceiver.ACTION_DISMISSED
            putExtra(MessageActionReceiver.EXTRA_SENDER, sender)
        }
        builder.setDeleteIntent(
            PendingIntent.getBroadcast(
                context,
                notificationId,
                dismissed,
                PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag(),
            ),
        )
    }

    /** Drop a sender's conversation card and forget its message history. */
    fun cancelConversation(context: Context, sender: String) {
        val who = sender.ifBlank { "Unknown sender" }
        try {
            context.getSystemService(NotificationManager::class.java)?.cancel(conversationId(who))
        } catch (_: Exception) {
        }
        clearThreadHistory(context, who)
    }

    /** The next message from [sender] starts a fresh conversation card. */
    fun clearThreadHistory(context: Context, sender: String) {
        val who = sender.ifBlank { "Unknown sender" }
        try {
            context.applicationContext
                .getSharedPreferences(THREAD_PREFS, Context.MODE_PRIVATE)
                .edit().remove("t_" + who.hashCode()).apply()
        } catch (_: Exception) {
        }
    }

    private fun immutableFlag(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0

    /**
     * Add a "Copy code" action that copies straight to the clipboard and closes
     * the notification, without opening the app.
     */
    fun actionCopyCode(
        context: Context,
        builder: Notification.Builder,
        notificationContext: Context,
        notificationId: Int,
        code: String,
        expiresAt: Long,
    ) {
        if (code.isBlank()) return
        val copy = Intent(notificationContext, CopyCodeActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK
            putExtra(CopyCodeActivity.EXTRA_CODE, code.trim())
            putExtra(CopyCodeActivity.EXTRA_NOTIFICATION_ID, notificationId)
        }
        val pending = PendingIntent.getActivity(
            notificationContext,
            notificationId * 31 + 7,
            copy,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        builder.addAction(
            Notification.Action.Builder(
                android.graphics.drawable.Icon.createWithResource(context, R.drawable.ic_notif_copy),
                "Copy code",
                pending,
            ).build()
        )
    }

    /** Keep the last few messages from one sender, newest last. */
    private fun appendThreadMessage(
        context: Context,
        sender: String,
        body: String,
        date: Long,
    ): List<Pair<Long, String>> {
        val prefs = context.applicationContext
            .getSharedPreferences(THREAD_PREFS, Context.MODE_PRIVATE)
        val key = "t_" + sender.hashCode()
        val cutoff = System.currentTimeMillis() - THREAD_TTL_MS
        val items = ArrayList<Pair<Long, String>>()
        try {
            val array = JSONArray(prefs.getString(key, "[]") ?: "[]")
            for (i in 0 until array.length()) {
                val o = array.optJSONObject(i) ?: continue
                val at = o.optLong("date")
                if (at >= cutoff) items.add(at to o.optString("body"))
            }
        } catch (_: Exception) {
        }
        // Same message delivered twice (receiver + headless engine) must not
        // appear twice in the conversation card.
        if (items.none { it.first == date && it.second == body }) {
            items.add(date to body)
        }
        while (items.size > THREAD_MAX) items.removeAt(0)
        val out = JSONArray()
        for (item in items) {
            out.put(JSONObject().put("date", item.first).put("body", item.second))
        }
        prefs.edit().putString(key, out.toString()).apply()
        return items
    }

    /**
     * Message conversation notification ids live in their own namespace
     * (0x3…), separate from reminder cards (0x1…) and OTP alerts (0x2…), so a
     * conversation hash can never replace a reminder or an OTP card.
     * Positive, stable, distinct per sender conversation.
     */
    fun conversationId(sender: String): Int {
        val who = sender.ifBlank { "Unknown sender" }
        return MESSAGE_ID_BASE or ("conversation|$who".hashCode() and 0x0FFFFFFF)
    }

    const val MESSAGE_ID_BASE = 0x30000000

    /** Positive, stable, and distinct per message. */
    private fun stableId(sender: String, date: Long): Int {
        val raw = "$sender|$date".hashCode()
        return if (raw == Int.MIN_VALUE) 1 else kotlin.math.abs(raw)
    }
}
