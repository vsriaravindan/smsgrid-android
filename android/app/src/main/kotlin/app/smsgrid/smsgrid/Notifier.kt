package app.smsgrid.smsgrid

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build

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
     * One notification per arriving message, keyed by a stable id so two
     * deliveries of the same SMS update rather than stack.
     */
    fun message(context: Context, sender: String, body: String, date: Long) {
        if (!canPost(context)) return
        ensureChannels(context)

        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val who = sender.ifBlank { "Unknown sender" }

        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_MESSAGES)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }

        builder
            .setContentTitle(who)
            .setContentText(body)
            .setSmallIcon(R.drawable.ic_stat_message)
            .setWhen(if (date > 0) date else System.currentTimeMillis())
            .setShowWhen(true)
            .setAutoCancel(true)
            .setContentIntent(open)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setPriority(Notification.PRIORITY_HIGH)

        if (body.length > 120) {
            builder.style = Notification.BigTextStyle().bigText(body)
        }

        try {
            manager.notify(stableId(sender, date), builder.build())
        } catch (_: SecurityException) {
            // Permission revoked between the check and the post.
        }
    }

    /** Positive, stable, and distinct per message. */
    private fun stableId(sender: String, date: Long): Int {
        val raw = "$sender|$date".hashCode()
        return if (raw == Int.MIN_VALUE) 1 else kotlin.math.abs(raw)
    }
}
