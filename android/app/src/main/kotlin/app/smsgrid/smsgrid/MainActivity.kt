package app.smsgrid.smsgrid

import android.app.role.RoleManager
import android.content.Intent
import android.database.Cursor
import android.provider.Settings
import android.net.Uri
import android.provider.Telephony
import android.telephony.SmsManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Hosts the Flutter UI and exposes exactly two native capabilities:
 *
 *  * reading the device SMS inbox (and draining what [SmsReceiver] buffered), and
 *  * arming reminder alarms through [ReminderScheduler].
 *
 * Classification, extraction and storage all live in Dart, so this class stays
 * deliberately thin — a query, a cursor walk, a list of maps. That keeps the
 * platform surface small enough to audit, which matters for an app whose entire
 * permission request is "read my text messages".
 */
class MainActivity : FlutterFragmentActivity() {

    private val smsChannel = "app.smsgrid/sms"
    private val notificationChannel = "app.smsgrid/notifications"

    /// Recipient and body from a `sms:` / `smsto:` intent, consumed once by Dart.
    private var pendingCompose: Map<String, Any?>? = null

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        captureComposeIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureComposeIntent(intent)
    }

    /// Turn a `smsto:+91...?body=...` intent into a compose request.
    private fun captureComposeIntent(intent: Intent?) {
        if (intent?.action != Intent.ACTION_SENDTO && intent?.action != Intent.ACTION_VIEW) return
        val uri = intent.data ?: return
        if (uri.scheme !in setOf("sms", "smsto", "mms", "mmsto")) return
        val to = uri.schemeSpecificPart.substringBefore('?').trim()
        val body = intent.getStringExtra("sms_body")
            ?: uri.getQueryParameter("body")
            ?: ""
        pendingCompose = mapOf("to" to to, "body" to body)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, smsChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "readInbox" -> {
                        val limit = call.argument<Int>("limit") ?: 2000
                        val since = call.argument<Long>("since")
                        try {
                            result.success(readInbox(limit, since))
                        } catch (error: SecurityException) {
                            result.error("no_permission", "SMS permission was not granted", null)
                        } catch (error: Exception) {
                            result.error("read_failed", error.message, null)
                        }
                    }

                    // Messages that arrived while this process was alive were
                    // buffered by SmsReceiver; this is the only exit for that
                    // buffer. Without it the receiver collected messages nobody
                    // ever read.
                    "drainPending" -> result.success(SmsBridge.drain())

                    // The compose activity's hand-off: Dart asks once, then it is
                    // cleared so a rotation does not reopen the same message.
                    // The settings switch, mirrored so the receiver (which runs
                    // with the app closed) can honour it.
                    "setNotificationsEnabled" -> {
                        val enabled = call.argument<Boolean>("enabled") ?: true
                        Notifier.setEnabled(this, enabled)
                        result.success(null)
                    }

                    "isDefaultSmsApp" -> {
                        result.success(SmsRoles.isDefaultSmsApp(this))
                    }

                    "canRequestDefaultSmsApp" -> {
                        result.success(SmsRoles.hasRoleManager(this))
                    }

                    // Ask for the SMS role. On Android 10+ the system shows its own
                    // prompt; older versions fall back to the settings screen.
                    "requestDefaultSmsApp" -> {
                        // Report what actually happened. Silently returning success
                        // is how a dead button looks identical to a working one.
                        try {
                            result.success(SmsRoles.requestRole(this))
                        } catch (error: Exception) {
                            result.error("role_failed", error.message, null)
                        }
                    }

                    // A direct trip to Android's own Default apps screen. Some
                    // OEM skins swallow the role prompt entirely, and this is the
                    // one route they cannot intercept.
                    "openDefaultAppsSettings" -> {
                        val opened = try {
                            startActivity(Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS))
                            true
                        } catch (_: Exception) {
                            try {
                                startActivity(
                                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                        data = android.net.Uri.parse("package:$packageName")
                                    }
                                )
                                true
                            } catch (_: Exception) {
                                false
                            }
                        }
                        result.success(opened)
                    }

                    // Which eligibility requirement this device dislikes, so the
                    // user can see it instead of guessing.
                    "smsRoleReport" -> {
                        try {
                            result.success(SmsRoles.report(this))
                        } catch (error: Exception) {
                            result.error("report_failed", error.message, null)
                        }
                    }

                    "consumeComposeIntent" -> {
                        result.success(pendingCompose)
                        pendingCompose = null
                    }

                    "sendSms" -> {
                        val to = call.argument<String>("to").orEmpty()
                        val body = call.argument<String>("body").orEmpty()
                        if (to.isBlank() || body.isBlank()) {
                            result.error("empty", "A recipient and a message are required", null)
                            return@setMethodCallHandler
                        }
                        try {
                            SmsManager.getDefault()
                                .sendTextMessage(to, null, body, null, null)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("send_failed", error.message, null)
                        }
                    }

                    "countInbox" -> {
                        try {
                            result.success(countInbox())
                        } catch (error: SecurityException) {
                            result.error("no_permission", "SMS permission was not granted", null)
                        } catch (error: Exception) {
                            result.error("count_failed", error.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, notificationChannel)
            .setMethodCallHandler { call, result ->
                when (call.method) {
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
                            ReminderScheduler.sync(this, alarms)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("sync_failed", error.message, null)
                        }
                    }

                    "cancelAll" -> {
                        ReminderScheduler.cancelAll(this)
                        result.success(null)
                    }

                    // Post a notification right now — used when a one-time code
                    // arrives, so the user never has to open the app to read it.
                    "notify" -> {
                        val id = call.argument<Int>("id") ?: 0
                        val title = call.argument<String>("title") ?: "SMSGrid"
                        val body = call.argument<String>("body") ?: ""
                        val channel = call.argument<String>("channel")
                            ?: ReminderScheduler.OTP_CHANNEL_ID
                        try {
                            ReminderScheduler.showNow(this, id, title, body, channel)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("notify_failed", error.message, null)
                        }
                    }

                    else -> result.notImplemented()
                }
            }

        ReminderScheduler.ensureChannel(this)
        ReminderScheduler.ensureOtpChannel(this)
        Notifier.ensureChannels(this)
    }

    /**
     * Count the messages [readInbox] would return.
     *
     * The empty-body filter has to be in the selection, not just in the read loop,
     * or the count reports rows that the importer silently drops and the "on
     * device" figure never matches what is actually sorted.
     */
    private fun countInbox(): Int {
        contentResolver.query(
            Uri.parse("content://sms/inbox"),
            arrayOf("_id"),
            "body IS NOT NULL AND body != ''",
            null, null
        ).use { cursor ->
            return cursor?.count ?: 0
        }
    }

    /** Every inbox message, newest first, as plain maps for Dart. */
    private fun readInbox(limit: Int, since: Long?): List<Map<String, Any?>> {
        val projection = arrayOf("_id", "address", "body", "date", "read")
        val selection = if (since != null) "date > ?" else null
        val selectionArgs = if (since != null) arrayOf(since.toString()) else null
        // The limit belongs in the URI query parameters, not glued onto the sort
        // order string — sortOrder is passed through to SQLite verbatim, and
        // building SQL by concatenation is how a limit becomes an injection point.
        val order = "date DESC"

        val out = ArrayList<Map<String, Any?>>()
        var cursor: Cursor? = null
        try {
            cursor = contentResolver.query(
                Uri.parse("content://sms/inbox"),
                projection, selection, selectionArgs, order
            )
            if (cursor == null) return out

            val idIndex = cursor.getColumnIndexOrThrow("_id")
            val addressIndex = cursor.getColumnIndexOrThrow("address")
            val bodyIndex = cursor.getColumnIndexOrThrow("body")
            val dateIndex = cursor.getColumnIndexOrThrow("date")
            val readIndex = cursor.getColumnIndexOrThrow("read")

            while (cursor.moveToNext() && out.size < limit) {
                val address = cursor.getString(addressIndex) ?: ""
                val body = cursor.getString(bodyIndex) ?: ""
                if (body.isEmpty()) continue
                out.add(
                    mapOf(
                        "id" to cursor.getLong(idIndex).toString(),
                        "address" to address,
                        "body" to body,
                        "date" to cursor.getLong(dateIndex),
                        "read" to (cursor.getInt(readIndex) == 1),
                    )
                )
            }
        } finally {
            cursor?.close()
        }
        return out
    }
}
