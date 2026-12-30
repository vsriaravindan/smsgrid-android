package app.smsgrid.smsgrid

import android.app.AlarmManager
import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * One nudge, two weeks after a successful backup, to write a fresh file.
 *
 * The app stores everything locally with Android backup disabled, so the
 * encrypted file is the only recovery path. A reminder is not a backup itself;
 * it is the cheapest way to stop the only copy going stale.
 */
object BackupReminder {
    private const val PREFS = "smsgrid_backup_reminder"
    private const val KEY_AT = "at"
    const val EXTRA_BACKUP = "backup_reminder"
    private const val REQUEST_CODE = 990017

    fun schedule(context: Context, atMs: Long) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putLong(KEY_AT, atMs).apply()
        arm(context, atMs)
    }

    fun rearm(context: Context) {
        val at = stored(context) ?: return
        if (at > System.currentTimeMillis()) arm(context, at)
    }

    fun stored(context: Context): Long? {
        val v = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getLong(KEY_AT, 0L)
        return if (v > 0L) v else null
    }

    fun clear(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(KEY_AT).apply()
    }

    private fun arm(context: Context, atMs: Long) {
        val manager = context.getSystemService(AlarmManager::class.java) ?: return
        val intent = Intent(context, BackupReminderReceiver::class.java)
        val pending = PendingIntent.getBroadcast(
            context,
            REQUEST_CODE,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0,
        )
        val exact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S || manager.canScheduleExactAlarms()
        try {
            if (exact) {
                manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMs, pending)
            } else {
                manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMs, pending)
            }
        } catch (_: SecurityException) {
            manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, atMs, pending)
        }
    }
}

class BackupReminderReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (!Notifier.enabled(context) || !NotificationPolicy.backupEnabled(context)) return
        val now = System.currentTimeMillis()
        val at = BackupReminder.stored(context)
        // The alarm fired: clear its timestamp so a reboot does not fire it again.
        BackupReminder.clear(context)
        if (at == null || at > now + 1000) return
        ReminderScheduler.ensureChannel(context)
        val manager = context.getSystemService(android.app.NotificationManager::class.java) ?: return
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, ReminderScheduler.CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        builder
            .setContentTitle("Back up SMSGrid")
            .setContentText("Two weeks since your last encrypted backup. Save a fresh file.")
            .setSmallIcon(R.drawable.ic_stat_reminder)
            .setAutoCancel(true)
            .setContentIntent(open)
            .setWhen(now)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
        try {
            manager.notify(990017, builder.build())
        } catch (_: SecurityException) {
        }
    }
}
