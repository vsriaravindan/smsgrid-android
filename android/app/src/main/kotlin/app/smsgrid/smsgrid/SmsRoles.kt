package app.smsgrid.smsgrid

import android.app.role.RoleManager
import android.content.Context
import android.os.Build
import android.provider.Telephony

/**
 * Whether SMSGrid is the phone's default SMS app.
 *
 * This decides two different modes of operation, so it is worth one place:
 * as a normal app it receives `SMS_RECEIVED` and the system's own SMS app stores
 * and announces messages; as the default app it receives `SMS_DELIVER` and must
 * do both itself.
 */
object SmsRoles {

    fun isDefaultSmsApp(context: Context): Boolean {
        return try {
            Telephony.Sms.getDefaultSmsPackage(context) == context.packageName
        } catch (_: Exception) {
            false
        }
    }

    /** True when the OS has a role manager at all (Android 10+). */
    fun hasRoleManager(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        return context.getSystemService(RoleManager::class.java)?.isRoleAvailable(RoleManager.ROLE_SMS) == true
    }

    /** True when this device can show the system role prompt (Android 10+). */
    fun canRequestRole(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val manager = context.getSystemService(RoleManager::class.java) ?: return false
        return manager.isRoleAvailable(RoleManager.ROLE_SMS) &&
            !manager.isRoleHeld(RoleManager.ROLE_SMS)
    }
}
