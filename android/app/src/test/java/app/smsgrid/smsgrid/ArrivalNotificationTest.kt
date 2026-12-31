package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf

/**
 * The receiver's instant alert (Notifier.notifyArrival): posted in Kotlin the
 * moment the SMS arrives, with a Copy code action when the text carries a code
 * — no waiting for the headless Flutter engine that used to delay it 20-40 s.
 */
@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [35])
class ArrivalNotificationTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val nm: NotificationManager get() = context.getSystemService(NotificationManager::class.java)

    @org.junit.Before
    fun setUp() {
        shadowOf(context as android.app.Application)
            .grantPermissions(android.Manifest.permission.POST_NOTIFICATIONS)
        Notifier.setEnabled(context, true)
    }

    @Test
    fun anOtpArrivalIsAlertedImmediatelyWithCopyCodeAndMarkAsRead() {
        val now = System.currentTimeMillis()
        Notifier.notifyArrival(context, "VM-HDFCBK", "482913 is your OTP for login.", now)

        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        val posted = RobolectricShadows.single(nm)
        val titles = posted.actions.map { it.title.toString() }
        assertEquals(listOf("Copy", "Delete"), titles)
        assertTrue("a code card should expire itself", posted.timeoutAfter in 1..(11 * 60 * 1000L))
    }

    @Test
    fun oneTimePasswordWithoutYour_isStillAnOtpCard() {
        val posted = OtpQuick.find(
            "438300 is One-Time Password for INR 2204.00 transaction towards AMAZON " +
                "using ICICI Bank Credit Card XX5005. OTPs are SECRET. DO NOT disclose",
            System.currentTimeMillis(),
        )
        org.junit.Assert.assertNotNull(posted)
        assertEquals("438300", posted!!.code)
    }

    @Test
    fun aPlainMessageGetsReplyAndMarkAsRead() {
        Notifier.notifyArrival(context, "+919840000000", "Dinner at 8?", System.currentTimeMillis())
        val posted = RobolectricShadows.single(nm)
        assertEquals(listOf("Reply", "Mark as read"), posted.actions.map { it.title.toString() })
        assertEquals(0L, posted.timeoutAfter)
        org.junit.Assert.assertNotNull(posted.deleteIntent)
    }

    @Test
    fun switchingNotificationsOffSuppressesTheInstantAlert() {
        Notifier.setEnabled(context, false)
        Notifier.notifyArrival(context, "VM-HDFCBK", "482913 is your OTP for login.", System.currentTimeMillis())
        assertEquals(0, RobolectricShadows.activeNotifications(nm))
        Notifier.setEnabled(context, true)
    }

    @Test
    fun aSecondTextFromTheSameSenderUpdatesOneConversationCard() {
        val now = System.currentTimeMillis()
        Notifier.notifyArrival(context, "VM-HDFCBK", "First message", now - 1000)
        Notifier.notifyArrival(context, "VM-HDFCBK", "Second message", now)
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
        val posted = RobolectricShadows.single(nm)
        val messages = posted.extras.getParcelableArray("android.messages")
        assertEquals(2, messages?.size)
    }
}
