package app.smsgrid.smsgrid

import android.app.role.RoleManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.provider.Telephony
import android.telephony.TelephonyManager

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

    /**
     * Ask the OS for the SMS role.
     *
     * Returns what actually happened rather than assuming success: a role prompt
     * that never appears is indistinguishable from a dead button, and the caller
     * needs to be able to say which it was.
     */
    /** Which app Android currently treats as the SMS app, for the diagnostic line. */
    fun currentDefaultSmsPackage(context: Context): String {
        return try {
            Telephony.Sms.getDefaultSmsPackage(context) ?: "none"
        } catch (_: Exception) {
            "unknown"
        }
    }

    fun requestRole(context: android.app.Activity): String {
        if (isDefaultSmsApp(context)) return "already_default"

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val manager = context.getSystemService(RoleManager::class.java)
            if (manager != null && manager.isRoleAvailable(RoleManager.ROLE_SMS)) {
                return try {
                    context.startActivity(manager.createRequestRoleIntent(RoleManager.ROLE_SMS))
                    "role_prompt"
                } catch (error: Exception) {
                    openDefaultAppsSettings(context, "role_error:${error.javaClass.simpleName}")
                }
            }
        }

        // Android 9 and older: the only mechanism is the system's own change dialog.
        return try {
            context.startActivity(
                Intent(Telephony.Sms.Intents.ACTION_CHANGE_DEFAULT).apply {
                    putExtra(Telephony.Sms.Intents.EXTRA_PACKAGE_NAME, context.packageName)
                }
            )
            "change_dialog"
        } catch (error: Exception) {
            openDefaultAppsSettings(context, "no_change_dialog")
        }
    }

    private fun openDefaultAppsSettings(context: Context, outcome: String): String {
        return try {
            context.startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS))
            "$outcome+settings"
        } catch (error: Exception) {
            "$outcome+settings_failed"
        }
    }

    /**
     * What this device thinks of our eligibility, requirement by requirement.
     *
     * Without a device in hand this is the only honest way to find out which piece
     * Android is unhappy with: the app asks its own PackageManager the same
     * questions the role system does.
     */
    fun report(context: Context): Map<String, Any?> {
        val pm = context.packageManager
        val pkg = context.packageName
        fun resolves(intent: Intent): Boolean = try {
            pm.queryIntentActivities(intent, 0).isNotEmpty()
        } catch (_: Exception) {
            false
        }
        fun receives(intent: Intent): Boolean = try {
            pm.queryBroadcastReceivers(intent, 0).isNotEmpty()
        } catch (_: Exception) {
            false
        }
        fun services(intent: Intent): Boolean = try {
            pm.queryIntentServices(intent, 0).isNotEmpty()
        } catch (_: Exception) {
            false
        }

        val sendTo = Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:12345")).setPackage(pkg)
        val deliver = Intent("android.provider.Telephony.SMS_DELIVER").setPackage(pkg)
        val wap = Intent("android.provider.Telephony.WAP_PUSH_DELIVER").apply {
            setPackage(pkg)
            type = "application/vnd.wap.mms-message"
        }
        val respond = Intent(TelephonyManager.ACTION_RESPOND_VIA_MESSAGE, Uri.parse("smsto:12345"))
            .setPackage(pkg)

        val manager = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            context.getSystemService(RoleManager::class.java)
        } else {
            null
        }

        return mapOf(
            "sdk" to Build.VERSION.SDK_INT,
            "package" to pkg,
            "isDefault" to isDefaultSmsApp(context),
            "currentDefaultSms" to currentDefaultSmsPackage(context),
            "roleAvailable" to (manager?.isRoleAvailable(RoleManager.ROLE_SMS) ?: false),
            "roleHeld" to (manager?.isRoleHeld(RoleManager.ROLE_SMS) ?: false),
            "hasSendToActivity" to resolves(sendTo),
            "hasDeliverReceiver" to receives(deliver),
            "hasWapPushReceiver" to receives(wap),
            "hasRespondService" to services(respond),
        )
    }

    /** True when this device can show the system role prompt (Android 10+). */
    fun canRequestRole(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return false
        val manager = context.getSystemService(RoleManager::class.java) ?: return false
        return manager.isRoleAvailable(RoleManager.ROLE_SMS) &&
            !manager.isRoleHeld(RoleManager.ROLE_SMS)
    }
}
