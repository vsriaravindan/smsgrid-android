package app.smsgrid.smsgrid

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Re-arms reminders after a reboot or an app update.
 *
 * AlarmManager forgets everything when the device restarts. Without this, every
 * reminder scheduled before a reboot silently never fires — which is exactly the
 * kind of bug that makes a reminder feature feel broken without ever throwing.
 */
class BootReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED,
            Intent.ACTION_MY_PACKAGE_REPLACED,
            "android.intent.action.QUICKBOOT_POWERON",
            // A changed clock or time zone can move every future instant relative
            // to now; re-arm from the stored alarms so none is left behind
            // (Fossify Messages reschedules on the same broadcasts).
            Intent.ACTION_TIME_CHANGED,
            Intent.ACTION_TIMEZONE_CHANGED,
            -> {
                ReminderScheduler.rearm(context)
                BackupReminder.rearm(context)
                ScheduledSmsScheduler.rearm(context)
            }
        }
    }
}
