package app.smsgrid.smsgrid

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.database.sqlite.SQLiteDatabase
import android.net.Uri
import android.os.Build
import android.telephony.SmsManager
import org.json.JSONArray
import org.json.JSONObject

/**
 * The one send path for every outbound SMS: compose, inline notification reply,
 * RESPOND_VIA_MESSAGE and scheduled messages.
 *
 * A sent message must be written to the system Sent folder (when SMSGrid is the
 * default SMS app) and queued for the Dart parser as an outbound row, so every
 * screen sees it immediately and an outbox sweep later adopts rather than
 * duplicates it. Delivery reports arrive through [SmsStatusReceiver] and are
 * kept in [DeliveryStatusStore] keyed by the local row id.
 */
object SmsSender {

    fun send(
        context: Context,
        to: String,
        body: String,
        subscriptionId: Int? = null,
        localKey: String? = null,
        record: Boolean = true,
    ): Boolean {
        val address = to.trim()
        if (address.isEmpty() || body.isEmpty()) return false
        val manager = managerFor(context, subscriptionId)
            ?: throw IllegalStateException("This device reports no SMS service")
        val parts = manager.divideMessage(body)
        val key = localKey ?: "local_sent_${System.currentTimeMillis() * 1000}"

        if (record) DeliveryStatusStore.start(context, key, parts.size)
        if (parts.size > 1) {
            val sentIntents = ArrayList<PendingIntent>(parts.size)
            val deliveredIntents = ArrayList<PendingIntent>(parts.size)
            if (record) {
                for (i in parts.indices) {
                    sentIntents.add(statusIntent(context, key, i, parts.size, "sent"))
                    deliveredIntents.add(statusIntent(context, key, i, parts.size, "delivered"))
                }
            }
            if (record) {
                manager.sendMultipartTextMessage(address, null, parts, sentIntents, deliveredIntents)
            } else {
                manager.sendMultipartTextMessage(address, null, parts, null, null)
            }
        } else {
            if (record) {
                val sent = statusIntent(context, key, 0, 1, "sent")
                val delivered = statusIntent(context, key, 0, 1, "delivered")
                manager.sendTextMessage(address, null, body, sent, delivered)
            } else {
                manager.sendTextMessage(address, null, body, null, null)
            }
        }
        if (record) {
            persistSent(context, address, body, subscriptionId)
            PendingSmsStore.append(
                context = context,
                id = key,
                address = address,
                body = body,
                date = System.currentTimeMillis(),
                direction = "out",
                read = true,
            )
            BackgroundIngest.schedule(context)
        }
        return true
    }

    private fun managerFor(context: Context, subscriptionId: Int?): SmsManager? {
        val base = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(SmsManager::class.java)
        } else {
            @Suppress("DEPRECATION")
            SmsManager.getDefault()
        }
        if (subscriptionId == null || subscriptionId <= 0) return base
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                base?.createForSubscriptionId(subscriptionId)
            } else {
                @Suppress("DEPRECATION")
                SmsManager.getSmsManagerForSubscriptionId(subscriptionId)
            }
        } catch (_: Exception) {
            base
        }
    }

    private fun statusIntent(
        context: Context,
        key: String,
        part: Int,
        parts: Int,
        action: String,
    ): PendingIntent {
        val intent = Intent(context, SmsStatusReceiver::class.java).apply {
            this.action = action
            putExtra(SmsStatusReceiver.EXTRA_KEY, key)
            putExtra(SmsStatusReceiver.EXTRA_PART, part)
            putExtra(SmsStatusReceiver.EXTRA_PARTS, parts)
        }
        val request = (key.hashCode() * 31 + part * 7 + if (action == "delivered") 1 else 0)
        return PendingIntent.getBroadcast(
            context,
            request,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    /** Write to the system Sent folder; best-effort, never masks a send failure. */
    fun persistSent(context: Context, to: String, body: String, subscriptionId: Int? = null) {
        val now = System.currentTimeMillis()
        val values = ContentValues().apply {
            put("address", to)
            put("body", body)
            put("date", now)
            put("date_sent", now)
            put("read", 1)
            put("seen", 1)
            put("type", 2) // Telephony.Sms.MESSAGE_TYPE_SENT
            if (subscriptionId != null && subscriptionId > 0) put("sub_id", subscriptionId)
        }
        try {
            context.contentResolver.insert(Uri.parse("content://sms/sent"), values)
        } catch (_: Exception) {
            // Not the default app, or no write access: the message still went out.
        }
    }
}

/**
 * Delivery/sent receipts for outgoing parts. Keyed by the local external id so
 * the detail screen can read "Sent", "Delivered" or "Failed to send".
 */
object DeliveryStatusStore {
    private const val PREFS = "smsgrid_delivery_status"

    private fun prefs(context: Context) = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun readAll(context: Context): JSONObject {
        return try {
            JSONObject(prefs(context).getString("status", "{}") ?: "{}")
        } catch (_: Exception) {
            JSONObject()
        }
    }

    private fun writeAll(context: Context, json: JSONObject) {
        prefs(context).edit().putString("status", json.toString()).apply()
    }

    fun start(context: Context, key: String, parts: Int) {
        try {
            val all = readAll(context)
            val entry = JSONObject()
                .put("status", "sending")
                .put("parts", parts)
                .put("part_status", JSONObject())
                .put("updated_at", System.currentTimeMillis())
            all.put(key, entry)
            // Keep the map bounded: 200 most recent sends is plenty for details.
            if (all.length() > 200) {
                val keys = all.keys()
                val drop = ArrayList<String>()
                while (all.length() - drop.size > 200 && keys.hasNext()) drop.add(keys.next())
                drop.forEach { all.remove(it) }
            }
            writeAll(context, all)
        } catch (_: Exception) {
        }
    }

    fun updatePart(context: Context, key: String, part: Int, parts: Int, result: String) {
        try {
            val all = readAll(context)
            val entry = all.optJSONObject(key) ?: JSONObject()
            val map = entry.optJSONObject("part_status") ?: JSONObject()
            map.put(part.toString(), result)
            val failed = (0 until parts).any { map.optString(it.toString()) == "failed" }
            val delivered = (0 until parts).all { map.optString(it.toString()) == "delivered" }
            val sent = (0 until parts).all { map.optString(it.toString(), "").isNotEmpty() && map.optString(it.toString()) != "failed" }
            val agg = when {
                failed -> "failed"
                delivered -> "delivered"
                sent -> "sent"
                else -> "sending"
            }
            entry.put("status", agg)
            entry.put("parts", parts)
            entry.put("part_status", map)
            entry.put("updated_at", System.currentTimeMillis())
            all.put(key, entry)
            writeAll(context, all)
        } catch (_: Exception) {
        }
    }

    fun get(context: Context, key: String): String? {
        if (key.isEmpty()) return null
        return try {
            readAll(context).optJSONObject(key)?.optString("status")?.ifEmpty { null }
        } catch (_: Exception) {
            null
        }
    }
}

class SmsStatusReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val key = intent.getStringExtra(EXTRA_KEY).orEmpty()
        if (key.isEmpty()) return
        val part = intent.getIntExtra(EXTRA_PART, 0)
        val parts = intent.getIntExtra(EXTRA_PARTS, 1).coerceAtLeast(1)
        val result = when (intent.action) {
            "delivered" -> {
                if (resultCode == android.app.Activity.RESULT_OK) "delivered" else "failed"
            }
            else -> {
                if (resultCode == android.app.Activity.RESULT_OK) "sent" else "failed"
            }
        }
        DeliveryStatusStore.updatePart(context, key, part, parts, result)
    }

    companion object {
        const val EXTRA_KEY = "key"
        const val EXTRA_PART = "part"
        const val EXTRA_PARTS = "parts"
    }
}

/** Inline reply from a message notification. */
class ReplyReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != ACTION_REPLY) return
        val sender = intent.getStringExtra(EXTRA_SENDER).orEmpty()
        val results = RemoteInput.getResultsFromIntent(intent) ?: return
        val text = results.getCharSequence(KEY_REPLY_TEXT)?.toString()?.trim().orEmpty()
        if (sender.isBlank() || text.isEmpty()) return
        val notificationId = intent.getIntExtra(Notifier.EXTRA_NOTIFICATION_ID, Notifier.conversationId(sender))
        try {
            SmsSender.send(context, sender, text)
        } catch (_: Exception) {
            try {
                context.getSystemService(NotificationManager::class.java)?.cancel(notificationId)
            } catch (_: Exception) {
            }
            return
        }
        try {
            context.getSystemService(NotificationManager::class.java)?.cancel(notificationId)
            context.getSystemService(NotificationManager::class.java)
                ?.cancel(Notifier.otpConversationId(sender))
        } catch (_: Exception) {
        }
        markRead(context, sender)
        Notifier.clearThreadHistory(context, sender)
        try {
            context.sendBroadcast(Intent(ACTION_DATA_CHANGED).setPackage(context.packageName))
        } catch (_: Exception) {
        }
    }

    private fun markRead(context: Context, sender: String) {
        val file = context.getDatabasePath("smsgrid.db")
        if (!file.exists()) return
        try {
            val db = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
            db.use { d ->
                try {
                    d.execSQL("PRAGMA busy_timeout = 3000")
                } catch (_: Exception) {
                }
                if (sender.isBlank()) {
                    d.execSQL("UPDATE messages SET read = 1 WHERE read = 0")
                } else {
                    d.update("messages", ContentValues().apply { put("read", 1) },
                        "sender = ? AND read = 0", arrayOf(sender))
                }
            }
        } catch (_: Exception) {
        }
    }

    companion object {
        const val ACTION_REPLY = "app.smsgrid.message.REPLY"
        const val EXTRA_SENDER = "sender"
        const val KEY_REPLY_TEXT = "reply_text"
    }
}

/**
 * Schedules SMS the owner queued for later. The pending rows live in SQLite and
 * the alarm list is mirrored in SharedPreferences so a reboot can re-arm them
 * without Flutter. When the alarm fires the receiver sends through the same
 * [SmsSender] path and records status + notification.
 */
object ScheduledSmsScheduler {
    private const val PREFS = "smsgrid_scheduled_sms"
    private const val KEY = "alarms"
    const val ACTION_FIRE = "app.smsgrid.SCHEDULED_SMS_FIRE"
    const val EXTRA_ID = "id"
    private const val CHANNEL_ID = "smsgrid_scheduled"

    data class Alarm(
        val id: Int,
        val at: Long,
        val to: String,
        val body: String,
        val subscriptionId: Int?,
    )

    private fun prefs(context: Context) = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun stored(context: Context): List<Alarm> {
        val raw = prefs(context).getString(KEY, null) ?: return emptyList()
        return try {
            val arr = JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                val o = arr.optJSONObject(i) ?: return@mapNotNull null
                val id = o.optInt("id", -1)
                val at = o.optLong("at", 0L)
                if (id < 0 || at <= 0L) return@mapNotNull null
                Alarm(
                    id = id,
                    at = at,
                    to = o.optString("to"),
                    body = o.optString("body"),
                    subscriptionId = if (o.has("subscriptionId") && !o.isNull("subscriptionId")) o.optInt("subscriptionId") else null,
                )
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    private fun save(context: Context, alarms: List<Alarm>) {
        val arr = JSONArray()
        alarms.forEach { a ->
            arr.put(
                JSONObject()
                    .put("id", a.id)
                    .put("at", a.at)
                    .put("to", a.to)
                    .put("body", a.body)
                    .put("subscriptionId", a.subscriptionId ?: JSONObject.NULL)
            )
        }
        prefs(context).edit().putString(KEY, arr.toString()).apply()
    }

    fun schedule(context: Context, alarm: Alarm) {
        val existing = stored(context).filterNot { it.id == alarm.id } + alarm
        save(context, existing)
        ensureChannel(context)
        arm(context, alarm)
    }

    fun cancel(context: Context, id: Int) {
        val existing = stored(context)
        val target = existing.firstOrNull { it.id == id }
        save(context, existing.filterNot { it.id == id })
        if (target != null) {
            try {
                val manager = context.getSystemService(AlarmManager::class.java)
                manager?.cancel(pendingIntent(context, target.id))
            } catch (_: Exception) {
            }
        }
    }

    fun rearm(context: Context) {
        val now = System.currentTimeMillis()
        val future = stored(context).filter { it.at > now }
        save(context, future)
        ensureChannel(context)
        future.forEach { arm(context, it) }
    }

    private fun arm(context: Context, alarm: Alarm) {
        if (alarm.at <= System.currentTimeMillis()) return
        val manager = context.getSystemService(AlarmManager::class.java) ?: return
        val pending = pendingIntent(context, alarm.id)
        val canExact = Build.VERSION.SDK_INT < Build.VERSION_CODES.S || manager.canScheduleExactAlarms()
        try {
            if (canExact) {
                manager.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
            } else {
                manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
            }
        } catch (_: SecurityException) {
            manager.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, alarm.at, pending)
        }
    }

    private fun pendingIntent(context: Context, id: Int): PendingIntent {
        val intent = Intent(context, ScheduledSmsReceiver::class.java).apply {
            action = ACTION_FIRE
            putExtra(EXTRA_ID, id)
        }
        return PendingIntent.getBroadcast(
            context,
            0x55000000 + (id and 0x00FFFFFF),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        manager.createNotificationChannel(
            NotificationChannel(
                CHANNEL_ID,
                "Scheduled messages",
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply { description = "Sent or failed scheduled SMS" }
        )
    }

    fun notifyResult(context: Context, id: Int, sent: Boolean) {
        if (!Notifier.enabled(context)) return
        try {
            ensureChannel(context)
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val open = PendingIntent.getActivity(
                context,
                0x56000000 + (id and 0x00FFFFFF),
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            builder
                .setContentTitle(if (sent) "Scheduled message sent" else "Scheduled message failed")
                .setContentText(if (sent) "Your scheduled SMS was sent." else "SMSGrid could not send the scheduled message.")
                .setSmallIcon(R.drawable.ic_stat_message)
                .setAutoCancel(true)
                .setContentIntent(open)
                .setVisibility(Notification.VISIBILITY_PRIVATE)
            manager.notify(0x57000000 + (id and 0x00FFFFFF), builder.build())
        } catch (_: Exception) {
        }
    }
}

class ScheduledSmsReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getIntExtra(ScheduledSmsScheduler.EXTRA_ID, -1)
        if (id < 0) return
        val alarms = ScheduledSmsScheduler.stored(context)
        val alarm = alarms.firstOrNull { it.id == id }
        ScheduledSmsScheduler.cancel(context, id)
        if (alarm == null) return
        var to = alarm.to
        var body = alarm.body
        var subId = alarm.subscriptionId
        var pending = true
        val file = context.getDatabasePath("smsgrid.db")
        if (file.exists()) {
            try {
                val db = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
                db.use { d ->
                    try {
                        d.execSQL("PRAGMA busy_timeout = 3000")
                    } catch (_: Exception) {
                    }
                    d.rawQuery("SELECT to_address, body, subscription_id, status FROM scheduled_sms WHERE id = ?", arrayOf(id.toString())).use { c ->
                        if (c.moveToFirst()) {
                            to = c.getString(0) ?: to
                            body = c.getString(1) ?: body
                            if (!c.isNull(2)) subId = c.getInt(2)
                            pending = (c.getString(3) ?: "pending") == "pending"
                        } else {
                            pending = false
                        }
                    }
                }
            } catch (_: Exception) {
            }
        }
        if (!pending) return
        var sent = false
        try {
            SmsSender.send(context, to, body, subId)
            sent = true
        } catch (_: Exception) {
        }
        try {
            val file = context.getDatabasePath("smsgrid.db")
            if (file.exists()) {
                val db = SQLiteDatabase.openDatabase(file.path, null, SQLiteDatabase.OPEN_READWRITE)
                db.use { d ->
                    try {
                        d.execSQL("PRAGMA busy_timeout = 3000")
                    } catch (_: Exception) {
                    }
                    val values = ContentValues().apply {
                        put("status", if (sent) "sent" else "failed")
                        put("sent_at", System.currentTimeMillis())
                        if (!sent) put("error", "Could not send")
                    }
                    d.update("scheduled_sms", values, "id = ?", arrayOf(id.toString()))
                }
            }
        } catch (_: Exception) {
        }
        ScheduledSmsScheduler.notifyResult(context, id, sent)
        try {
            context.sendBroadcast(Intent(ACTION_DATA_CHANGED).setPackage(context.packageName))
        } catch (_: Exception) {
        }
    }
}
