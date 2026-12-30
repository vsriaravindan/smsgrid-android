package app.smsgrid.smsgrid

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject

/** One scheduled reminder. [code]/[expiresAt] are set for one-time-code alerts. */
data class ReminderAlarm(
    val id: Int,
    val at: Long,
    val title: String,
    val body: String,
    val code: String = "",
    val expiresAt: Long = 0L,
    /// Sender address for a one-time-code alert, so tapping it opens that SMS.
    val sender: String = "",
)

/**
 * Schedules reminders as real Android alarms.
 *
 * The Dart side owns the reminder rows; this object owns the clock. It keeps its
 * own copy of everything it armed in SharedPreferences, because after a reboot
 * there is no Flutter engine to ask — the alarms are gone and something has to
 * know they existed. [rearm] replays that copy on boot.
 *
 * Exactness is a request, not a right. Android 12+ lets the user revoke
 * `SCHEDULE_EXACT_ALARM` per app, so every arm goes through
 * [AlarmManager.canScheduleExactAlarms] and falls back to an inexact alarm rather
 * than throwing `SecurityException` and losing the reminder entirely.
 */
object ReminderScheduler {

    private const val PREFS = "smsgrid_alarms"
    private const val KEY = "alarms"
    const val CHANNEL_ID = "smsgrid_reminders"

    /// One-time codes get their own channel so they can be silenced separately
    /// from bill reminders, and at high importance: a code that shows up quietly
    /// under a stack of marketing is a code the user misses.
    const val OTP_CHANNEL_ID = "smsgrid_otp"
    const val EXTRA_ID = "reminder_id"

    /// Notification ids are namespaced per kind so a code row id and a reminder
    /// row id (independent autoincrement sequences) can never overwrite each
    /// other's card, and neither can collide with message conversation ids
    /// (0x3…, see [Notifier.conversationId]).
    const val REMINDER_ID_BASE = 0x10000000
    const val OTP_ID_BASE = 0x20000000

    fun reminderNotificationId(id: Int): Int = REMINDER_ID_BASE or (id and 0x0FFFFFFF)
    fun otpNotificationId(id: Int): Int = OTP_ID_BASE or (id and 0x0FFFFFFF)

    fun ensureOtpChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(OTP_CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            OTP_CHANNEL_ID,
            "One-time codes",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "Codes from your SMS, so you do not have to open the app"
            enableVibration(true)
        }
        manager.createNotificationChannel(channel)
    }

    /// Post a notification immediately (used for arriving OTPs).
    /// [code] adds the "Copy code" action; [expiresAt] lets the code card remove
    /// itself from the shade once the code is dead.
    fun showNow(
        context: Context,
        id: Int,
        title: String,
        body: String,
        channelId: String,
        code: String = "",
        expiresAt: Long = 0L,
        sender: String = "",
    ) {
        ensureChannel(context)
        ensureOtpChannel(context)
        notify(
            context,
            ReminderAlarm(
                id = id,
                at = System.currentTimeMillis(),
                title = title,
                body = body,
                code = code,
                expiresAt = expiresAt,
                sender = sender,
            ),
            channelId,
        )
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Reminders",
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = "Bills, tickets and parcels found in your SMS"
            enableVibration(true)
        }
        manager.createNotificationChannel(channel)
    }

    /**
     * Replace every armed alarm with [alarms]. Called on every app resume.
     *
     * Cancels only the AlarmManager registrations this object had previously put
     * in, and deliberately leaves the notification shade alone. This used to call
     * [cancelAll], whose `NotificationManager.cancelAll()` wiped the app's whole
     * shade on every resume — including the arriving-message alerts the user had
     * not read yet. A notification that has already fired belongs to the user
     * until they dismiss it; the only thing a reschedule may do is move the
     * clock. [cancelAll] is the other path (the notifications switch), and that
     * one is meant to clear the shade.
     */
    fun sync(context: Context, alarms: List<ReminderAlarm>) {
        val manager = context.getSystemService(AlarmManager::class.java)
        // Cancel before overwriting the list, while the old ids are still known.
        stored(context).forEach { manager?.cancel(pendingIntent(context, it.id)) }
        store(context, alarms)
        ensureChannel(context)
        alarms.forEach { arm(context, it) }
    }

    /**
     * The user turned notifications OFF: drop every armed alarm *and* clear this
     * app's notifications from the shade.
     *
     * This is the only caller of `NotificationManager.cancelAll()`. It is the
     * user asking the app to stop showing them, so clearing is the switch
     * working, not a side effect — unlike [sync], which runs unattended.
     */
    fun cancelAll(context: Context) {
        val manager = context.getSystemService(AlarmManager::class.java)
        stored(context).forEach { manager?.cancel(pendingIntent(context, it.id)) }
        store(context, emptyList())
        context.getSystemService(NotificationManager::class.java)?.cancelAll()
    }

    /** Re-arm everything still in the future. Called after boot and app update. */
    fun rearm(context: Context) {
        val now = System.currentTimeMillis()
        val future = stored(context).filter { it.at > now }
        store(context, future)
        ensureChannel(context)
        future.forEach { arm(context, it) }
    }

    /** Drop one alarm after it has fired, so a reboot cannot repeat it. */
    fun forget(context: Context, id: Int) {
        store(context, stored(context).filterNot { it.id == id })
    }

    /**
     * Snooze one reminder from its notification action: replace its stored
     * alarm with a new instant a day later and arm it. Keeps the same id so the
     * notification that replaces it is the same row.
     */
    fun rescheduleOne(context: Context, id: Int, at: Long, title: String, body: String) {
        val updated = stored(context).filterNot { it.id == id } +
            ReminderAlarm(id = id, at = at, title = title, body = body)
        store(context, updated)
        ensureChannel(context)
        arm(context, ReminderAlarm(id = id, at = at, title = title, body = body))
    }

    private fun arm(context: Context, alarm: ReminderAlarm) {
        if (alarm.at <= System.currentTimeMillis()) return
        val manager = context.getSystemService(AlarmManager::class.java) ?: return
        val pending = pendingIntent(context, alarm.id)
        val canBeExact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
            manager.canScheduleExactAlarms()
        try {
            if (canBeExact) {
                manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
            } else {
                manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
            }
        } catch (_: SecurityException) {
            // Permission revoked between the check and the call. An inexact alarm
            // that arrives within the hour beats no reminder at all.
            manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
        }
    }

    fun notify(
        context: Context,
        alarm: ReminderAlarm,
        channelId: String = CHANNEL_ID,
    ) {
        ensureChannel(context)
        ensureOtpChannel(context)
        val isOtp = channelId == OTP_CHANNEL_ID
        if (isOtp) {
            if (!NotificationPolicy.otpEnabled(context)) return
        } else {
            if (!NotificationPolicy.remindersEnabled(context)) return
        }
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val hide = NotificationPolicy.hideContent(context)
        val open = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_ID, alarm.id)
            // A code alert opens the SMS it came from, not just the inbox.
            if (channelId == OTP_CHANNEL_ID && alarm.sender.isNotBlank()) {
                putExtra(Notifier.EXTRA_OPEN_SENDER, alarm.sender)
                putExtra(Notifier.EXTRA_OPEN_DATE, System.currentTimeMillis())
            }
        }
        val contentIntent = PendingIntent.getActivity(
            context,
            alarm.id,
            open,
            PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag(),
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, channelId)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        val notificationId = if (isOtp) otpNotificationId(alarm.id) else reminderNotificationId(alarm.id)
        if (channelId == CHANNEL_ID) {
            builder.addAction(
                0,
                "Mark done",
                actionIntent(context, alarm, ReminderActionReceiver.ACTION_DONE, 1),
            )
            builder.addAction(
                0,
                "Snooze 1 day",
                actionIntent(context, alarm, ReminderActionReceiver.ACTION_SNOOZE, 2),
            )
        }
        if (isOtp) {
            // Copy straight from the shade: the whole point of a code alert is
            // that the owner never has to open anything to use it.
            if (!hide) {
                Notifier.actionCopyCode(context, builder, context, notificationId, alarm.code, alarm.expiresAt)
                if (alarm.code.isNotBlank()) {
                    builder.setStyle(Notification.BigTextStyle().bigText(alarm.body))
                }
            } else {
                builder.setStyle(Notification.BigTextStyle().bigText("Content hidden"))
            }
        } else if (hide) {
            builder.setStyle(Notification.BigTextStyle().bigText("Content hidden"))
        } else if (alarm.body.length > 90) {
            builder.setStyle(Notification.BigTextStyle().bigText(alarm.body))
        }
        builder
            .setContentTitle(if (hide) (if (isOtp) "One-time code" else "Reminder") else alarm.title)
            .setContentText(if (hide) "Tap to open SMSGrid" else alarm.body)
            // Never the launcher icon: a status-bar icon is tinted flat by the
            // OEM, so a full-colour launcher bitmap renders as a white blob. The
            // OTP channel keeps the message glyph (a code is something you were
            // sent); everything else — bills, tickets, parcels — gets its own
            // bell, so a reminder is distinguishable from a new message.
            .setSmallIcon(
                if (isOtp) R.drawable.ic_stat_message
                else R.drawable.ic_stat_reminder,
            )
            .setAutoCancel(true)
            .setContentIntent(contentIntent)
            .setWhen(alarm.at)
            .setVisibility(
                if (hide) Notification.VISIBILITY_PRIVATE else Notification.VISIBILITY_PUBLIC
            )
            .setCategory(if (isOtp) Notification.CATEGORY_MESSAGE else Notification.CATEGORY_REMINDER)
        if (isOtp) {
            builder.setColor(android.graphics.Color.parseColor("#56E1E6"))
            builder.setPriority(Notification.PRIORITY_HIGH)
            // A dead code is noise: drop the card from the shade when it expires.
            if (alarm.expiresAt > System.currentTimeMillis() &&
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            ) {
                builder.setTimeoutAfter(
                    (alarm.expiresAt - System.currentTimeMillis()).coerceAtLeast(1000L)
                )
            }
        }
        manager.notify(notificationId, builder.build())
    }

    private fun actionIntent(
        context: Context,
        alarm: ReminderAlarm,
        action: String,
        slot: Int,
    ): PendingIntent {
        val intent = Intent(context, ReminderActionReceiver::class.java).apply {
            this.action = action
            putExtra(EXTRA_ID, alarm.id)
            putExtra(ReminderActionReceiver.EXTRA_TITLE, alarm.title)
            putExtra(ReminderActionReceiver.EXTRA_BODY, alarm.body)
        }
        return PendingIntent.getBroadcast(
            context,
            alarm.id * 10 + slot,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag(),
        )
    }

    private fun pendingIntent(context: Context, id: Int): PendingIntent {
        val intent = Intent(context, ReminderAlarmReceiver::class.java).apply {
            putExtra(EXTRA_ID, id)
        }
        return PendingIntent.getBroadcast(
            context,
            id,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or immutableFlag(),
        )
    }

    private fun immutableFlag(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0

    fun stored(context: Context): List<ReminderAlarm> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY, null) ?: return emptyList()
        return try {
            val array = JSONArray(raw)
            (0 until array.length()).mapNotNull { index ->
                val item = array.optJSONObject(index) ?: return@mapNotNull null
                ReminderAlarm(
                    id = item.optInt("id"),
                    at = item.optLong("at"),
                    title = item.optString("title"),
                    body = item.optString("body"),
                    code = item.optString("code"),
                    expiresAt = item.optLong("expiresAt"),
                    sender = item.optString("sender"),
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun store(context: Context, alarms: List<ReminderAlarm>) {
        val array = JSONArray()
        alarms.forEach { alarm ->
            array.put(
                JSONObject()
                    .put("id", alarm.id)
                    .put("at", alarm.at)
                    .put("title", alarm.title)
                    .put("body", alarm.body)
                    .put("code", alarm.code)
                    .put("expiresAt", alarm.expiresAt)
                    .put("sender", alarm.sender)
            )
        }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY, array.toString())
            .apply()
    }
}
