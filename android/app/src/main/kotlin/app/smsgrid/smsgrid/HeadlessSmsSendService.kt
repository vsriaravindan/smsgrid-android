package app.smsgrid.smsgrid

import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.telephony.TelephonyManager

/**
 * Sends a message when the user replies from a notification or another app.
 *
 * Android requires a default SMS app to handle `ACTION_RESPOND_VIA_MESSAGE`, which
 * is how "reply" on a heads-up notification reaches the SMS app. Without it the
 * app is not offered as a default handler at all.
 *
 * It goes through [SmsSender], so the reply is also written to the sent folder
 * and queued as an outbound row for the Dart parser instead of disappearing from
 * the owner's history.
 */
class HeadlessSmsSendService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == TelephonyManager.ACTION_RESPOND_VIA_MESSAGE) {
            val recipients = intent.data?.schemeSpecificPart
                ?.split(',', ';')
                ?.map { it.trim() }
                ?.filter { it.isNotEmpty() }
                .orEmpty()
            val body = intent.getStringExtra(Intent.EXTRA_TEXT).orEmpty()
            if (recipients.isNotEmpty() && body.isNotEmpty()) {
                try {
                    for (recipient in recipients) {
                        SmsSender.send(this, recipient, body)
                    }
                } catch (_: Exception) {
                    // Nothing to report to: the caller already finished.
                }
            }
        }
        stopSelf(startId)
        return START_NOT_STICKY
    }
}
