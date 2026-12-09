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
                id = "${sender}_$timestamp",
                address = sender,
                body = body,
                date = timestamp
            )
            // Notify from here, not from Dart: the receiver runs whether or not
            // the app is open, which is exactly when an alert is worth having.
            if (!SmsRoles.isDefaultSmsApp(context)) {
                Notifier.message(context, sender, body, timestamp)
            }
        }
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
    private val pending = ArrayList<Map<String, Any?>>()

    fun deliver(id: String, address: String, body: String, date: Long) {
        synchronized(pending) {
            pending.add(
                mapOf(
                    "id" to id,
                    "address" to address,
                    "body" to body,
                    "date" to date
                )
            )
            if (pending.size > 200) pending.removeAt(0)
        }
    }

    /** Take everything buffered since the last call. */
    fun drain(): List<Map<String, Any?>> {
        synchronized(pending) {
            val copy = ArrayList(pending)
            pending.clear()
            return copy
        }
    }
}
