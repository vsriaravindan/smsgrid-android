package app.smsgrid.smsgrid

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.GeneratedPluginRegistrant
import org.json.JSONArray
import org.json.JSONObject

/**
 * Persists SMS arrivals until something drains them.
 *
 * The old buffer lived in a static list, so a receiver that ran while the app
 * process was not alive delivered its message to memory that died with the
 * process — the SMS survived in the system provider, but nothing parsed it until
 * the next app open. SharedPreferences outlives the process, which is what makes
 * background ingest possible.
 */
object PendingSmsStore {
    private const val PREFS = "smsgrid_pending_sms"
    private const val KEY = "items"
    private const val MAX = 100

    @Synchronized
    fun append(
        context: Context,
        id: String,
        address: String,
        body: String,
        date: Long,
        direction: String = "in",
        read: Boolean = false,
    ) {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = try {
            JSONArray(prefs.getString(KEY, "[]") ?: "[]")
        } catch (_: Exception) {
            JSONArray()
        }
        // JSONArray has no remove-first; rebuild when full.
        val items = ArrayList<JSONObject>()
        for (i in 0 until array.length()) {
            array.optJSONObject(i)?.let { items.add(it) }
        }
        while (items.size >= MAX) items.removeAt(0)
        items.add(
            JSONObject()
                .put("id", id)
                .put("address", address)
                .put("body", body)
                .put("date", date)
                .put("direction", direction)
                .put("read", read)
        )
        val out = JSONArray()
        items.forEach { out.put(it) }
        prefs.edit().putString(KEY, out.toString()).apply()
    }

    @Synchronized
    fun drain(context: Context): List<Map<String, Any?>> {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY, "[]") ?: "[]"
        prefs.edit().remove(KEY).apply()
        val out = ArrayList<Map<String, Any?>>()
        try {
            val array = JSONArray(raw)
            for (i in 0 until array.length()) {
                val o = array.optJSONObject(i) ?: continue
                out.add(
                    mapOf(
                        "id" to o.optString("id"),
                        "address" to o.optString("address"),
                        "body" to o.optString("body"),
                        "date" to o.optLong("date"),
                        "direction" to o.optString("direction", "in"),
                        "read" to o.optBoolean("read", false),
                    )
                )
            }
        } catch (_: Exception) {
        }
        return out
    }

    fun hasItems(context: Context): Boolean {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val raw = prefs.getString(KEY, null) ?: return false
        return raw.length > 2
    }

    /** Remove a queued arrival the owner deleted from its notification. */
    @Synchronized
    fun removeMatching(context: Context, address: String, body: String, date: Long) {
        val prefs = context.applicationContext
            .getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val array = try {
            JSONArray(prefs.getString(KEY, "[]") ?: "[]")
        } catch (_: Exception) {
            return
        }
        val out = JSONArray()
        for (i in 0 until array.length()) {
            val o = array.optJSONObject(i) ?: continue
            val same = o.optString("address") == address &&
                o.optString("body") == body &&
                kotlin.math.abs(o.optLong("date") - date) <= 2000L
            if (!same) out.put(o)
        }
        prefs.edit().putString(KEY, out.toString()).apply()
    }
}

/**
 * Runs the Dart ingest path in a headless Flutter engine when an SMS arrives
 * while SMSGrid is not on screen.
 *
 * The receiver still owns the clock and the notification channels, but parsing
 * (OTP, money, bills, cards) lives in Dart exactly once. The background engine
 * registers the sqflite plugin, opens the same database, ingests the queued
 * message, schedules reminders and posts the result, then tells native it is
 * done. While the UI is in the foreground [isForeground] is true and the
 * existing six-second drain keeps the live list moving instead.
 */
object BackgroundIngest {
    @Volatile
    var isForeground: Boolean = false

    private const val TIMEOUT_MS = 15_000L
    private val handler = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var appContext: Context? = null
    private var generation = 0
    private var wakeLock: android.os.PowerManager.WakeLock? = null

    fun schedule(context: Context) {
        val app = context.applicationContext
        appContext = app
        if (isForeground) return
        if (engine != null) return
        val mine = ++generation
        try {
            // The broadcast receiver returns within milliseconds; without a wake
            // lock Android may freeze this process before the headless isolate
            // finishes, which is what made the background parse wait for the
            // timeout. Hold the CPU for as long as the engine is allowed to run.
            try {
                val pm = app.getSystemService(Context.POWER_SERVICE) as? android.os.PowerManager
                wakeLock = pm?.newWakeLock(
                    android.os.PowerManager.PARTIAL_WAKE_LOCK,
                    "smsgrid:ingest",
                )?.apply { acquire(TIMEOUT_MS) }
            } catch (_: Exception) {
            }
            val flutterEngine = FlutterEngine(app)
            engine = flutterEngine
            GeneratedPluginRegistrant.registerWith(flutterEngine)

            val channel = MethodChannel(
                flutterEngine.dartExecutor.binaryMessenger,
                "app.smsgrid/background",
            )
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "drainQueue" -> result.success(PendingSmsStore.drain(app))
                    "notifyCode" -> {
                        val id = call.argument<Int>("id") ?: 0
                        val title = call.argument<String>("title") ?: "One-time code"
                        val body = call.argument<String>("body") ?: ""
                        val code = call.argument<String>("code") ?: ""
                        val expiresAt = call.argument<Number>("expiresAt")?.toLong() ?: 0L
                        val sender = call.argument<String>("sender") ?: ""
                        try {
                            if (Notifier.enabled(app)) {
                                ReminderScheduler.showNow(
                                    app,
                                    id,
                                    title,
                                    body,
                                    ReminderScheduler.OTP_CHANNEL_ID,
                                    code,
                                    expiresAt,
                                    sender,
                                )
                            }
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "notifyMessage" -> {
                        val sender = call.argument<String>("sender") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        val date = call.argument<Number>("date")?.toLong() ?: System.currentTimeMillis()
                        val code = call.argument<String>("code") ?: ""
                        val expiresAt = call.argument<Number>("expiresAt")?.toLong() ?: 0L
                        try {
                            Notifier.message(app, sender, body, date, code, expiresAt)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "sync" -> {
                        val raw = call.argument<List<Map<String, Any?>>>("alarms").orEmpty()
                        val alarms = raw.mapNotNull { item ->
                            val id = (item["id"] as? Number)?.toInt() ?: return@mapNotNull null
                            val at = (item["at"] as? Number)?.toLong() ?: return@mapNotNull null
                            ReminderAlarm(
                                id = id,
                                at = at,
                                title = item["title"] as? String ?: "Reminder",
                                body = item["body"] as? String ?: "",
                            )
                        }
                        try {
                            ReminderScheduler.sync(app, alarms)
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    }
                    "updateWidget" -> {
                        OtpWidgetProvider.update(
                            app,
                            call.argument<String>("code").orEmpty(),
                            call.argument<String>("sender").orEmpty(),
                            call.argument<String>("purpose").orEmpty(),
                            call.argument<Number>("expiresAt")?.toLong() ?: 0L,
                        )
                        result.success(null)
                    }
                    "done" -> {
                        // The receiver already posted the alert when the SMS
                        // arrived (Notifier.notifyArrival). A failed parse must
                        // not post a second one; the raw message simply stays in
                        // the SQLite inbox for the next app open's sweep.
                        result.success(null)
                        finish(app)
                    }
                    else -> result.notImplemented()
                }
            }

            flutterEngine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(
                    // lib/src/background.dart — the wrong path here made every
                    // headless run fail to find its entry point, so background
                    // SMS produced no notification until the 20 s timeout.
                    "package:smsgrid/src/background.dart",
                    "backgroundMain",
                )
            )
            handler.postDelayed({
                // The engine never called back within the window (hung or
                // crashed before done). The owner was already alerted by the
                // receiver; leave the raw message queued for the next arrival or
                // app open to parse — retrying in a tight loop would only burn
                // battery, and alerting again would duplicate the card.
                if (mine != generation || engine == null) return@postDelayed
                finish(app, retryQueued = false)
            }, TIMEOUT_MS)
        } catch (_: Exception) {
            engine = null
            // Engine could not start: the receiver already alerted; the message
            // stays queued and is parsed on the next arrival or app open.
            finish(app, retryQueued = false)
        }
    }

    private fun finish(app: Context, retryQueued: Boolean = true) {
        val e = engine
        engine = null
        try {
            e?.destroy()
        } catch (_: Exception) {
        }
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
        handler.removeCallbacksAndMessages(null)
        if (retryQueued && !isForeground && PendingSmsStore.hasItems(app)) {
            handler.postDelayed({ schedule(app) }, 500)
        }
    }
}
