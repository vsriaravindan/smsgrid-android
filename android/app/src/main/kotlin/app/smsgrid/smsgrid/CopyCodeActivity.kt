package app.smsgrid.smsgrid

import android.app.Activity
import android.app.NotificationManager
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.widget.Toast

/**
 * Copies a one-time code straight from its notification.
 *
 * Android 10+ refuses clipboard writes from a background BroadcastReceiver
 * ("Denying clipboard access ... not in focus"), so a notification action
 * cannot simply be a receiver. A translucent, no-history activity is the
 * reliable route on every version: the system allows it to start from the
 * notification tap, it holds focus for the instant the copy happens, then it
 * finishes without ever showing a screen.
 */
class CopyCodeActivity : Activity() {

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val code = intent.getStringExtra(EXTRA_CODE).orEmpty().trim()
        val notificationId = intent.getIntExtra(EXTRA_NOTIFICATION_ID, 0)
        if (code.isNotEmpty()) {
            try {
                val clipboard = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                clipboard?.setPrimaryClip(ClipData.newPlainText("One-time code", code))
                // Android 13+ draws its own clipboard confirmation over the
                // screen; an extra toast there would be a duplicate.
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                    Toast.makeText(applicationContext, "Code $code copied", Toast.LENGTH_SHORT).show()
                }
            } catch (_: Exception) {
            }
            try {
                if (notificationId != 0) {
                    val manager = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    manager?.cancel(notificationId)
                }
            } catch (_: Exception) {
            }
        }
        finish()
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }

    companion object {
        const val EXTRA_CODE = "copy_code"
        const val EXTRA_NOTIFICATION_ID = "copy_notification_id"
    }
}
