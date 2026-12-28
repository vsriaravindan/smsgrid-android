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
    fun append(context: Context, id: String, address: String, body: String, date: Long) {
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

    private const val TIMEOUT_MS = 20_000L
    private val handler = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var appContext: Context? = null
    private var generation = 0

    fun schedule(context: Context) {
        val app = context.applicationContext
        appContext = app
        if (isForeground) return
        if (engine != null) return
        val mine = ++generation
        try {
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
                        val failed = call.argument<Boolean>("failed") == true
                        if (failed) {
                            PendingSmsStore.drain(app).forEach { m ->
                                try {
                                    Notifier.message(
                                        app,
                                        m["address"] as? String ?: "",
                                        m["body"] as? String ?: "",
                                        (m["date"] as? Number)?.toLong()
                                            ?: System.currentTimeMillis(),
                                    )
                                } catch (_: Exception) {
                                }
                            }
                        }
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
                // crashed before done). A message waiting in the queue must
                // still reach the shade, so alert on the raw text and let the
                // next app open sync the parsed copy from the system inbox.
                if (mine != generation || engine == null) return@postDelayed
                notifyRawQueue(app)
                finish(app)
            }, TIMEOUT_MS)
        } catch (_: Exception) {
            engine = null
            // If the engine cannot start, at least alert on the raw SMS; parsing
            // will happen on the next app open from the system inbox.
            notifyRawQueue(app)
        }
    }

    /** Alert on every still-queued raw SMS, then empty the queue. */
    private fun notifyRawQueue(app: Context) {
        try {
            PendingSmsStore.drain(app).forEach { m ->
                try {
                    Notifier.message(
                        app,
                        m["address"] as? String ?: "",
                        m["body"] as? String ?: "",
                        (m["date"] as? Number)?.toLong() ?: System.currentTimeMillis(),
                    )
                } catch (_: Exception) {
                }
            }
        } catch (_: Exception) {
        }
    }

    private fun finish(app: Context) {
        val e = engine
        engine = null
        try {
            e?.destroy()
        } catch (_: Exception) {
        }
        handler.removeCallbacksAndMessages(null)
        if (!isForeground && PendingSmsStore.hasItems(app)) {
            handler.postDelayed({ schedule(app) }, 500)
        }
    }
}
