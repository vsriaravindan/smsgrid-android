package app.smsgrid.smsgrid

import android.app.AlarmManager
import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
// Robolectric 4.14.1 bundles android-all up to SDK 35; the project targets 36.
@org.robolectric.annotation.Config(sdk = [35])
class ReminderSchedulerTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()

    /** The bug: a reschedule on every resume must not clear the shade. */
    @Test
    fun sync_does_not_cancel_the_notification_shade() {
        ReminderScheduler.sync(context, listOf(ReminderAlarm(1, System.currentTimeMillis() + 3_600_000, "Bill", "Rs 4320 due")))
        // Post something the user has not read.
        ReminderScheduler.notify(context, ReminderAlarm(99, System.currentTimeMillis(), "Bank", "OTP 481920"))
        val nm = context.getSystemService(NotificationManager::class.java)
        nm.notify(99, android.app.Notification.Builder(context, ReminderScheduler.CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_message).setContentTitle("Bank").setContentText("OTP").build())
        assertEquals(1, RobolectricShadows.activeNotifications(nm))

        ReminderScheduler.sync(context, emptyList())

        assertEquals(
            "sync() cleared the shade - the resume bug is back",
            1,
            RobolectricShadows.activeNotifications(nm),
        )
    }

    /** The switch: cancelling notifications must clear the shade. */
    @Test
    fun cancelAll_does_clear_the_shade() {
        val nm = context.getSystemService(NotificationManager::class.java)
        nm.notify(99, android.app.Notification.Builder(context, ReminderScheduler.CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_message).setContentTitle("Bank").setContentText("OTP").build())
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        ReminderScheduler.cancelAll(context)
        assertEquals(0, RobolectricShadows.activeNotifications(nm))
    }

    /** The icon: a reminder must never fall back to the launcher icon. */
    @Test
    fun reminder_icon_is_the_status_bar_glyph() {
        ReminderScheduler.notify(context, ReminderAlarm(7, System.currentTimeMillis(), "Parcel", "Out for delivery"))
        val nm = context.getSystemService(NotificationManager::class.java)
        val posted = RobolectricShadows.single(nm)
        assertEquals(
            "the reminder must use ic_stat_reminder, not the launcher icon",
            context.resources.getIdentifier("ic_stat_reminder", "drawable", context.packageName),
            posted.smallIcon.resId,
        )
        assertFalse(posted.smallIcon.resId == context.applicationInfo.icon)
    }

    @Test
    fun sync_arms_only_what_it_was_given() {
        ReminderScheduler.sync(context, listOf(ReminderAlarm(5, System.currentTimeMillis() + 7_200_000, "Bill", "due")))
        val stored = ReminderScheduler.stored(context)
        assertEquals(1, stored.size)
        assertEquals(5, stored.first().id)
        val am = context.getSystemService(AlarmManager::class.java)
        assertEquals(1, RobolectricShadows.scheduledAlarms(am))
    }
}

object RobolectricShadows {
    fun activeNotifications(nm: NotificationManager): Int =
        org.robolectric.Shadows.shadowOf(nm).activeNotifications.size

    fun single(nm: NotificationManager): android.app.Notification =
        org.robolectric.Shadows.shadowOf(nm).allNotifications.last()

    fun scheduledAlarms(am: AlarmManager): Int =
        org.robolectric.Shadows.shadowOf(am).scheduledAlarms.size
}
