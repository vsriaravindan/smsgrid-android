package app.smsgrid.smsgrid

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Fires when a reminder is due.
 *
 * The alarm carries only an id: the title and body are read back from
 * [ReminderScheduler]'s persisted copy. That way an edited reminder cannot fire
 * with its old text, and a stale PendingIntent left over from a previous install
 * has nothing to say.
 */
class ReminderAlarmReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra(ReminderScheduler.EXTRA_ID, -1)
        if (id < 0) return
        val alarm = ReminderScheduler.stored(context).firstOrNull { it.id == id } ?: return
        ReminderScheduler.notify(context, alarm)
        ReminderScheduler.forget(context, id)
    }
}
