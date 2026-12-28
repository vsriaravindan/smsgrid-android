package app.smsgrid.smsgrid

import android.app.Activity
import android.app.role.RoleManager
import android.content.Intent
import android.provider.Telephony
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/**
 * The "Set as default SMS app" button must hand Android's role screen an intent
 * started **for result**.
 *
 * AOSP's RequestRoleActivity reads the requesting package with
 * `getCallingPackage()`, which is null unless `startActivityForResult` was used;
 * it then finishes immediately without drawing anything. With plain
 * `startActivity` the button reported "role_prompt" while no chooser ever
 * appeared — the exact "doesn't work on any Android" defect. These tests pin the
 * for-result launch (and the request code MainActivity listens for).
 */
@RunWith(RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [34])
class RoleRequestNativeTest {

    private fun activity(): Activity =
        Robolectric.buildActivity(Activity::class.java).setup().get()

    @Test
    fun onAndroid10Plus_theRoleIntent_isStartedForResultWithOurRequestCode() {
        val activity = activity()
        val roles = activity.getSystemService(RoleManager::class.java)
        shadowOf(roles).addAvailableRole(RoleManager.ROLE_SMS)

        val outcome = SmsRoles.requestRole(activity)

        assertEquals("role_prompt", outcome)
        val started = shadowOf(activity).nextStartedActivityForResult
        assertNotNull(
            "plain startActivity leaves getCallingPackage() null and the system role " +
                "screen closes without showing a dialog",
            started,
        )
        assertEquals(SmsRoles.REQUEST_CODE_SMS_ROLE, started.requestCode)
        // ACTION_REQUEST_ROLE / EXTRA_ROLE_NAME are hidden framework constants;
        // these are their stable literal values from RoleManager.createRequestRoleIntent.
        assertEquals("android.app.role.action.REQUEST_ROLE", started.intent.action)
        assertEquals(
            RoleManager.ROLE_SMS,
            started.intent.getStringExtra("android.intent.extra.ROLE_NAME"),
        )
    }

    @Test
    fun whenTheRoleIsUnavailable_theChangeDialog_isAlsoStartedForResult() {
        val activity = activity()
        // Robolectric reports every role unavailable unless a test adds it.
        val outcome = SmsRoles.requestRole(activity)

        assertEquals("change_dialog_no_role", outcome)
        val started = shadowOf(activity).nextStartedActivityForResult
        assertNotNull(started)
        assertEquals(SmsRoles.REQUEST_CODE_SMS_ROLE, started.requestCode)
        assertEquals(Telephony.Sms.Intents.ACTION_CHANGE_DEFAULT, started.intent.action)
        assertEquals(
            activity.packageName,
            started.intent.getStringExtra(Telephony.Sms.Intents.EXTRA_PACKAGE_NAME),
        )
    }

    @Test
    fun roleResult_reportsBothFactsDartNeeds() {
        val activity = activity()
        val map = SmsRoles.roleResult(activity)
        assertTrue(map.containsKey("isDefault"))
        assertTrue(map.containsKey("currentDefaultSms"))
        assertEquals(false, map["isDefault"])
    }

}
