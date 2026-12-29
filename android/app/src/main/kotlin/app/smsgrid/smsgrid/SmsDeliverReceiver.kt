package app.smsgrid.smsgrid

import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Telephony
import android.telephony.SmsMessage

/**
 * Receives SMS when SMSGrid is the device's default SMS app.
 *
 * This is a different contract from [SmsReceiver]. For a non-default app,
 * `SMS_RECEIVED` is a *passive notification* and the system's own SMS app stores
 * the message. Once SMSGrid becomes the default handler, nobody else stores it:
 * if this receiver does not write to the SMS provider, the message exists only in
 * this app's database and vanishes from the phone's message store. So it writes
 * to `content://sms/inbox` first, then hands a copy to the app.
 */
class SmsDeliverReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_DELIVER_ACTION) return
        val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return

        // One broadcast can carry several PDUs for a concatenated (multipart) SMS.
        // They must be joined into a single message, not stored as N fragments.
        val bySender = LinkedHashMap<String, StringBuilder>()
        var timestamp = 0L
        for (message in messages) {
            val body = message.messageBody ?: continue
            val sender = message.originatingAddress ?: ""
            bySender.getOrPut(sender) { StringBuilder() }.append(body)
            if (message.timestampMillis > timestamp) timestamp = message.timestampMillis
        }
        if (bySender.isEmpty()) return
        if (timestamp == 0L) timestamp = System.currentTimeMillis()

        for ((sender, bodyBuilder) in bySender) {
            val body = bodyBuilder.toString()
            persist(context, sender, body, timestamp)
            SmsBridge.deliver(
                context = context,
                id = "${sender}_$timestamp",
                address = sender,
                body = body,
                date = timestamp,
            )
            // Alert now, in the receiver itself: waiting for the headless Dart
            // engine took tens of seconds and let other SMS apps notify first.
            Notifier.notifyArrival(context, sender, body, timestamp)
        }
        // As the default SMS app the system's own notifier no longer exists;
        // Dart posts the alert after parsing the queued SMS (in a headless engine
        // when the UI is closed, or from the foreground drain when it is open).
        BackgroundIngest.schedule(context)
    }

    /** Write the message into the system SMS store, as the default handler must. */
    private fun persist(context: Context, sender: String, body: String, timestamp: Long) {
        val values = ContentValues().apply {
            put("address", sender)
            put("body", body)
            put("date", timestamp)
            put("date_sent", timestamp)
            put("read", 0)
            put("seen", 0)
            put("type", 1) // Telephony.Sms.MESSAGE_TYPE_INBOX
        }
        try {
            context.contentResolver.insert(Uri.parse("content://sms/inbox"), values)
        } catch (_: Exception) {
            // If the provider rejects the write, the app's own copy is still
            // ingested from the buffer above; better a missing system copy than a
            // crash while handling an incoming SMS.
        }
    }
}
