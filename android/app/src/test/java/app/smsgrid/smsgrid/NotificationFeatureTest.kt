package app.smsgrid.smsgrid

import android.app.Notification
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [35])
class NotificationFeatureTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()

    @org.junit.Before
    fun grantNotificationPermission() {
        org.robolectric.Shadows.shadowOf(context as android.app.Application)
            .grantPermissions(android.Manifest.permission.POST_NOTIFICATIONS)
    }

    @Test
    fun otpNotification_carriesCopyCodeActionAndExpires() {
        val expires = System.currentTimeMillis() + 5 * 60_000
        ReminderScheduler.showNow(
            context,
            77,
            "Code from HDFC Bank",
            "482913 · valid for 5 min",
            ReminderScheduler.OTP_CHANNEL_ID,
            "482913",
            expires,
        )
        val nm = context.getSystemService(NotificationManager::class.java)
        val posted = RobolectricShadows.single(nm)
        assertEquals(1, posted.actions.size)
        assertEquals("Copy code", posted.actions[0].title.toString())
        assertEquals(Notification.CATEGORY_MESSAGE, posted.category)
        assertEquals(Notification.VISIBILITY_PUBLIC, posted.visibility)
        assertTrue("a dead code should clear itself", posted.timeoutAfter > 0)
    }

    @Test
    fun copyCodeActivity_copiesCodeAndDismissesNotification() {
        ReminderScheduler.showNow(
            context,
            78,
            "Code from HDFC Bank",
            "482913 · valid for 5 min",
            ReminderScheduler.OTP_CHANNEL_ID,
            "482913",
            System.currentTimeMillis() + 5 * 60_000,
        )
        val nm = context.getSystemService(NotificationManager::class.java)
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        val intent = Intent(context, CopyCodeActivity::class.java).apply {
            putExtra(CopyCodeActivity.EXTRA_CODE, "482913")
            // The posted card lives under the OTP namespace, not the raw code id.
            putExtra(CopyCodeActivity.EXTRA_NOTIFICATION_ID, ReminderScheduler.otpNotificationId(78))
        }
        Robolectric.buildActivity(CopyCodeActivity::class.java, intent).setup()
        val clip = context.getSystemService(ClipboardManager::class.java).primaryClip
        assertEquals("482913", clip?.getItemAt(0)?.text?.toString())
        assertEquals(0, RobolectricShadows.activeNotifications(nm))
    }

    @Test
    fun messagesFromOneSender_collapseIntoOneConversation() {
        val now = System.currentTimeMillis()
        Notifier.message(context, "HDFC Bank", "First message", now - 1000)
        Notifier.message(context, "HDFC Bank", "Second message", now)
        val nm = context.getSystemService(NotificationManager::class.java)
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        val posted = RobolectricShadows.single(nm)
        val messages = posted.extras.getParcelableArray(Notification.EXTRA_MESSAGES)
        assertNotNull(messages)
        assertEquals(2, messages!!.size)
    }

    @Test
    fun messageWithLiveCode_offersCopyAction() {
        val now = System.currentTimeMillis()
        Notifier.message(
            context,
            "VM-HDFCBK",
            "482913 is your OTP. Valid for 30 minutes.",
            now,
            "482913",
            now + 30 * 60_000,
        )
        val nm = context.getSystemService(NotificationManager::class.java)
        val posted = RobolectricShadows.single(nm)
        val titles = posted.actions.map { it.title.toString() }
        assertEquals(listOf("Copy code", "Reply", "Mark as read"), titles)
    }
}
