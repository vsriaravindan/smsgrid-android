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
 * Parsing MMS (downloading the PDU, resolving the parts) is not implemented, and
 * this app does not claim it. The push is therefore *not* fetched, which means the
 * picture message is not saved anywhere: as the default handler nobody else can
 * save it either. Dropping it in silence would be the one dishonest option — the
 * phone would look as if no MMS had arrived at all — so the receiver says so once,
 * with the same stable notification id for every push, and moves on.
 */
class WapPushDeliverReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != "android.provider.Telephony.WAP_PUSH_DELIVER") return
        // A fixed timestamp keeps the id stable, so a burst of pushes collapses
        // into one notification instead of a stack of the same bad news.
        Notifier.message(
            context,
            "MMS not supported",
            "A picture message arrived and SMSGrid cannot open it, so it was not " +
                "saved. Set your old messaging app back as default if you receive MMS.",
            0L,
        )
    }
}
