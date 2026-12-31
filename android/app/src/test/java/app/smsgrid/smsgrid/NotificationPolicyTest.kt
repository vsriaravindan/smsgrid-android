package app.smsgrid.smsgrid

import android.app.NotificationManager
import android.content.Context
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf

/**
 * Notification policy: muted/blocked senders are silent before Dart runs, OTPs
 * use their own channel with the expiry printed in the SMS, and the per-type
 * switches are honoured by the receiver.
 */
@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [35])
class NotificationPolicyTest {

    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val nm: NotificationManager get() = context.getSystemService(NotificationManager::class.java)

    @Before
    fun setUp() {
        shadowOf(context as android.app.Application)
            .grantPermissions(android.Manifest.permission.POST_NOTIFICATIONS)
        Notifier.setEnabled(context, true)
        NotificationPolicy.setPolicy(
            context,
            messages = true,
            otp = true,
            reminders = true,
            backup = true,
            hideContent = false,
        )
        NotificationPolicy.setSuppressed(context, emptyList())
    }

    @Test
    fun suppressedSender_producesNoNotification() {
        val key = NotificationPolicy.senderKey("VM-HDFCBK")
        NotificationPolicy.setSuppressed(context, listOf(key))
        Notifier.notifyArrival(
            context,
            "VM-HDFCBK",
            "Rs 500 debited from your account",
            System.currentTimeMillis(),
        )
        assertEquals(0, RobolectricShadows.activeNotifications(nm))
        NotificationPolicy.setSuppressed(context, emptyList())
        Notifier.notifyArrival(
            context,
            "VM-HDFCBK",
            "Rs 500 debited from your account",
            System.currentTimeMillis(),
        )
        assertEquals(1, RobolectricShadows.activeNotifications(nm))
    }

    @Test
    fun otpCard_usesOtpChannel_andParsesPrintedValidity() {
        val now = System.currentTimeMillis()
        Notifier.notifyArrival(
            context,
            "VM-HDFCBK",
            "482913 is your OTP for login. Valid for 15 minutes. Do not share.",
            now,
        )
        val posted = RobolectricShadows.single(nm)
        assertEquals(ReminderScheduler.OTP_CHANNEL_ID, posted.channelId)
        val titles = posted.actions.map { it.title.toString() }
        assertEquals(listOf("Copy", "Delete"), titles)
        assertTrue(
            "expiry should be about 15 minutes, was ${posted.timeoutAfter}",
            posted.timeoutAfter in (14 * 60_000L)..(16 * 60_000L),
        )
    }

    @Test
    fun screenshotMessage_OneTimePasswordWithoutYour_getsCopyAndDelete() {
        val posted = OtpQuick.find(
            "438300 is One-Time Password for INR 2204.00 transaction towards AMAZON " +
                "using ICICI Bank Credit Card XX5005. OTPs are SECRET. DO NOT disclose",
            System.currentTimeMillis(),
        )
        org.junit.Assert.assertNotNull(posted)
        assertEquals("438300", posted!!.code)
        Notifier.notifyArrival(
            context,
            "AX-ICICIO-T",
            "438300 is One-Time Password for INR 2204.00 transaction towards AMAZON " +
                "using ICICI Bank Credit Card XX5005. OTPs are SECRET. DO NOT disclose",
            System.currentTimeMillis(),
        )
        val card = RobolectricShadows.single(nm)
        assertEquals(listOf("Copy", "Delete"), card.actions.map { it.title.toString() })
        assertEquals(ReminderScheduler.OTP_CHANNEL_ID, card.channelId)
    }

    @Test
    fun otpSwitchOff_fallsBackToPlainMessageWithoutCopyAction() {
        NotificationPolicy.setPolicy(
            context,
            messages = true,
            otp = false,
            reminders = true,
            backup = true,
            hideContent = false,
        )
        Notifier.notifyArrival(
            context,
            "VM-HDFCBK",
            "482913 is your OTP for login.",
            System.currentTimeMillis(),
        )
        val posted = RobolectricShadows.single(nm)
        assertEquals("smsgrid_messages", posted.channelId)
        assertFalse(posted.actions.map { it.title.toString() }.contains("Copy code"))
    }

    @Test
    fun hideContent_redactsTitleBodyAndCopyAction() {
        NotificationPolicy.setPolicy(
            context,
            messages = true,
            otp = true,
            reminders = true,
            backup = true,
            hideContent = true,
        )
        Notifier.notifyArrival(
            context,
            "VM-HDFCBK",
            "Your salary of Rs 90,000 is credited",
            System.currentTimeMillis(),
        )
        val posted = RobolectricShadows.single(nm)
        assertEquals("New message", posted.extras.getString("android.title"))
        assertEquals("Tap to open SMSGrid", posted.extras.getString("android.text"))
        assertEquals(android.app.Notification.VISIBILITY_PRIVATE, posted.visibility)
    }

    @Test
    fun senderKeyNormalizesRoutesAndNumbers() {
        assertEquals("HDFCBK-T", NotificationPolicy.senderKey("VM-HDFCBK-T"))
        assertEquals("9876543210", NotificationPolicy.senderKey("+91 98765 43210"))
        assertEquals("9876543210", NotificationPolicy.senderKey("09876543210"))
    }

    @Test
    fun otpQuick_findsPasswordCodeAndWaitHint() {
        val otp = OtpQuick.find(
            "6686 is the Password for your Ola Cabs Account. Valid for 5 minutes.",
            System.currentTimeMillis(),
        )
        org.junit.Assert.assertNotNull(otp)
        assertEquals("6686", otp!!.code)
        assertTrue(otp.expiresAt > System.currentTimeMillis() + 4 * 60_000L)
    }
}
