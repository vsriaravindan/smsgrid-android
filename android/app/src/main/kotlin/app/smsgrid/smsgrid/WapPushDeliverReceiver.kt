package app.smsgrid.smsgrid

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Receives MMS pushes when SMSGrid is the default SMS app.
 *
 * A default SMS app must declare this receiver — Android treats the SMS_DELIVER
 * receiver, this one, the SENDTO activity and the RESPOND_VIA_MESSAGE service as
 * one set, and leaving any of them out keeps the app out of
 * Settings → Default apps → SMS app.
 *
 * Parsing MMS (downloading the PDU, resolving the parts) is not implemented. This
 * acknowledges the push and notifies nothing, rather than pretending to support
 * MMS it cannot display. Silence is the honest behaviour here; a message shown
 * wrongly is worse than one not shown at all.
 */
class WapPushDeliverReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != "android.provider.Telephony.WAP_PUSH_DELIVER") return
        // Deliberately no-op beyond stopping the system retry loop.
    }
}
