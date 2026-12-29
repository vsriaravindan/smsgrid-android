package app.smsgrid.smsgrid

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony

/**
 * Catches new SMS as they arrive and hands the text to Dart so it is classified
 * immediately.
 *
 * The receiver does not touch the database itself: it forwards to the Flutter
 * engine's background channel, which the Dart side owns. That keeps a single
 * writer (no native/SQLite race with the UI) and means the classification rules
 * live in exactly one place.
 */
class SmsReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return

        // One broadcast can carry several PDUs of a single concatenated SMS. Joined
        // by sender, they are one message; treated separately they were stored
        // several times and rang several times for one text.
        val bySender = LinkedHashMap<String, StringBuilder>()
        var timestamp = 0L
        for (message in messages) {
            val body = message.messageBody ?: continue
            if (body.isEmpty()) continue
            val sender = message.originatingAddress ?: ""
            bySender.getOrPut(sender) { StringBuilder() }.append(body)
            if (message.timestampMillis > timestamp) timestamp = message.timestampMillis
        }
        if (bySender.isEmpty()) return
        if (timestamp == 0L) timestamp = System.currentTimeMillis()

        for ((sender, builder) in bySender) {
            val body = builder.toString()
            SmsBridge.deliver(
                context = context,
                id = "${sender}_$timestamp",
                address = sender,
                body = body,
                date = timestamp
            )
            // Immediate alert from the receiver; the background engine only
            // parses and stores from here on.
            Notifier.notifyArrival(context, sender, body, timestamp)
        }
        // Parse in a headless engine when the UI is not on screen; the Dart side
        // posts the OTP or message notification after it has read the SMS.
        BackgroundIngest.schedule(context)
    }
}

/**
 * A tiny hand-off point between the receiver and Dart.
 *
 * The receiver may fire while the UI is not running, so this buffers the last
 * message and exposes it to Dart when the engine attaches. A full background
 * isolate would be the next step; buffering is honest about what we do today.
 */
object SmsBridge {
    /** Persist the arrival; survives this process dying before it is drained. */
    fun deliver(context: Context, id: String, address: String, body: String, date: Long) {
        PendingSmsStore.append(context, id, address, body, date)
    }

    /** Take everything buffered since the last call. */
    fun drain(context: Context): List<Map<String, Any?>> = PendingSmsStore.drain(context)
}
