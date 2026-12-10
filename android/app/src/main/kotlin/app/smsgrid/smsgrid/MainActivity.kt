package app.smsgrid.smsgrid

import android.app.role.RoleManager
import android.app.AlarmManager
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.ContactsContract
import android.provider.Settings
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

    private companion object {
        const val INBOX_URI = "content://sms/inbox"
        const val OUTBOX_URI = "content://sms/sent"
    }

    /// Recipient and body from a `sms:` / `smsto:` intent, consumed once by Dart.
    private var pendingCompose: Map<String, Any?>? = null

    /// Kept so a role request that the user answered can be reported back.
    private var smsChannelRef: MethodChannel? = null

    /// True between starting the system's "choose your SMS app" screen and the
    /// app coming back. Without this the app could not tell "the sheet never
    /// appeared" from "it appeared and was dismissed", which are the two things
    /// worth reporting.
    private var awaitingRoleChoice = false

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        captureComposeIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        if (!awaitingRoleChoice) return
        awaitingRoleChoice = false
        // The user has been to the chooser and come back. Say what is true now:
        // the role either moved or it did not, and both are answers.
        smsChannelRef?.invokeMethod(
            "roleRequestReturned",
            mapOf(
                "isDefault" to SmsRoles.isDefaultSmsApp(this),
                "currentDefaultSms" to SmsRoles.currentDefaultSmsPackage(this),
            ),
        )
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

        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, smsChannel)
        smsChannelRef = channel
        channel
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "readInbox" -> {
                        val limit = call.argument<Int>("limit") ?: 2000
                        val since = call.argument<Long>("since")
                        try {
                            result.success(readMessages(INBOX_URI, limit, since))
                        } catch (error: SecurityException) {
                            result.error("no_permission", "SMS permission was not granted", null)
                        } catch (error: Exception) {
                            result.error("read_failed", error.message, null)
                        }
                    }

                    // The sent folder, as its own channel method rather than a
                    // parameter on readInbox: a Dart build that predates this
                    // asks for readInbox only, and an absent method degrades it
                    // to "no outbound" instead of an argument mismatch.
                    "readOutbox" -> {
                        val limit = call.argument<Int>("limit") ?: 2000
                        val since = call.argument<Long>("since")
                        try {
                            result.success(readMessages(OUTBOX_URI, limit, since))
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
                            val outcome = SmsRoles.requestRole(this)
                            awaitingRoleChoice = outcome == "role_prompt" ||
                                outcome == "change_dialog" ||
                                outcome == "change_dialog_no_role"
                            result.success(outcome)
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
                        val to = call.argument<String>("to").orEmpty().trim()
                        val body = call.argument<String>("body").orEmpty()
                        if (to.isBlank() || body.isBlank()) {
                            result.error("empty", "A recipient and a message are required", null)
                            return@setMethodCallHandler
                        }
                        try {
                            sendSms(to, body)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("send_failed", error.message ?: "Could not send", null)
                        }
                    }

                    // Contact names, so a sender reads as a person and the compose
                    // screen can offer one. READ_CONTACTS is asked for by Dart; with
                    // it denied these return empty rather than throwing.
                    "lookupContacts" -> {
                        val numbers = call.argument<List<String>>("numbers").orEmpty()
                        result.success(lookupContacts(numbers))
                    }

                    "searchContacts" -> {
                        val query = call.argument<String>("query").orEmpty()
                        val limit = call.argument<Int>("limit") ?: 30
                        result.success(searchContacts(query, limit))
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

                    // Whether an alarm is even allowed to ring on the minute. The
                    // system can revoke SCHEDULE_EXACT_ALARM without telling the
                    // app, and an inexact alarm looks identical to an armed one
                    // from inside Dart — so this is the only way Settings can tell
                    // the owner the truth instead of showing a reminder that never
                    // fires.
                    "exactAlarmsAllowed" -> {
                        val manager = getSystemService(AlarmManager::class.java)
                        val allowed = manager == null ||
                            Build.VERSION.SDK_INT < Build.VERSION_CODES.S ||
                            manager.canScheduleExactAlarms()
                        result.success(allowed)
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
    /**
     * Send, then file a copy in the phone's Sent folder.
     *
     * As the default SMS app nobody else records what we send: without the insert
     * the message exists nowhere on the phone, so a conversation the owner reads
     * in any other app would be missing their own half of it. The insert is
     * best-effort — failing to file a copy must never look like failing to send.
     */
    private fun sendSms(to: String, body: String) {
        val manager = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            getSystemService(SmsManager::class.java)
        } else {
            @Suppress("DEPRECATION")
            SmsManager.getDefault()
        } ?: throw IllegalStateException("This device reports no SMS service")

        // sendTextMessage is single-part only; a message over 160 characters
        // silently truncates or throws, so divide it and send multipart.
        val parts = manager.divideMessage(body)
        if (parts.size > 1) {
            manager.sendMultipartTextMessage(to, null, parts, null, null)
        } else {
            manager.sendTextMessage(to, null, body, null, null)
        }
        persistSent(to, body)
    }

    private fun persistSent(to: String, body: String) {
        val now = System.currentTimeMillis()
        val values = ContentValues().apply {
            put("address", to)
            put("body", body)
            put("date", now)
            put("date_sent", now)
            put("read", 1)
            put("seen", 1)
            put("type", 2) // Telephony.Sms.MESSAGE_TYPE_SENT
        }
        try {
            contentResolver.insert(Uri.parse("content://sms/sent"), values)
        } catch (_: Exception) {
            // Not the default app, or no write access: the message still went out.
        }
    }

    private fun hasContactsPermission(): Boolean =
        checkSelfPermission(android.Manifest.permission.READ_CONTACTS) ==
            PackageManager.PERMISSION_GRANTED

    /** Last 10 digits, so "+91 98765 43210" and "9876543210" find one contact. */
    private fun normalizeNumber(raw: String): String {
        val digits = raw.filter { it.isDigit() }
        return if (digits.length > 10) digits.takeLast(10) else digits
    }

    /**
     * Display names for the addresses the inbox is showing.
     *
     * Accepts the sender list rather than one number: the inbox draws a screenful
     * at a time and a lookup per row would be a query per frame. Unknown numbers
     * are simply absent from the map and the caller keeps showing the number.
     */
    private fun lookupContacts(numbers: List<String>): Map<String, String> {
        if (!hasContactsPermission()) return emptyMap()
        val out = HashMap<String, String>()
        for (raw in numbers.distinct()) {
            val digits = normalizeNumber(raw)
            if (digits.length < 7) continue
            val uri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI,
                Uri.encode(digits),
            )
            try {
                contentResolver.query(
                    uri,
                    arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                    null, null, null,
                )?.use { cursor ->
                    if (cursor.moveToFirst()) {
                        val name = cursor.getString(0)
                        if (!name.isNullOrBlank()) out[raw] = name
                    }
                }
            } catch (_: Exception) {
                // A broken provider must not take the inbox down with it.
            }
        }
        return out
    }

    /** Contacts matching [query], for the compose screen's recipient picker. */
    private fun searchContacts(query: String, limit: Int): List<Map<String, Any?>> {
        if (!hasContactsPermission()) return emptyList()
        val out = ArrayList<Map<String, Any?>>()
        val seen = HashSet<String>()
        val projection = arrayOf(
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER,
        )
        val trimmed = query.trim()
        val selection = if (trimmed.isEmpty()) {
            null
        } else {
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} LIKE ?"
        }
        val args = if (trimmed.isEmpty()) null else arrayOf("%$trimmed%")
        try {
            contentResolver.query(
                ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                projection,
                selection,
                args,
                "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC",
            )?.use { cursor ->
                while (cursor.moveToNext() && out.size < limit) {
                    val name = cursor.getString(0) ?: continue
                    val number = cursor.getString(1) ?: continue
                    val key = normalizeNumber(number)
                    if (key.isEmpty() || !seen.add(key)) continue
                    out.add(mapOf("name" to name, "number" to number))
                }
            }
        } catch (_: Exception) {
            return emptyList()
        }
        return out
    }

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
    private fun readInbox(limit: Int, since: Long?): List<Map<String, Any?>> =
        readMessages(INBOX_URI, limit, since)

    /**
     * Every message in [uri]'s provider folder, newest first, as plain maps.
     *
     * One loop for both folders: the inbox and the sent folder differ only in the
     * URI, and a second copy of this cursor walk is how the two would drift apart
     * on the next `since` or null-body fix. `content://sms/inbox` and
     * `content://sms/sent` share the same columns, so the projection is valid for
     * both — but the `_id`s in them are separate sequences, which is why Dart
     * prefixes them apart.
     */
    private fun readMessages(uri: String, limit: Int, since: Long?): List<Map<String, Any?>> {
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
                Uri.parse(uri),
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
