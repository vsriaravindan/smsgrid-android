package app.smsgrid.smsgrid

import android.app.role.RoleManager
import android.app.AlarmManager
import android.content.BroadcastReceiver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.ContactsContract
import android.provider.Settings
import android.provider.Telephony
import android.telephony.SmsManager
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// Package-scoped broadcast from native receivers (notification "Mark as read",
/// reminder Done / Snooze) that changed SQLite behind the UI's back. The
/// foreground activity re-broadcasts it to Dart over the SMS channel so open
/// tabs and the cached views reload.
const val ACTION_DATA_CHANGED = "app.smsgrid.DATA_CHANGED"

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
        // Request codes for the Storage Access Framework round-trips. Distinct from
        // any the role chain uses, so a picker answer is never mistaken for a role
        // answer.
        const val REQUEST_SAVE_BACKUP = 4101
        const val REQUEST_OPEN_BACKUP = 4102
    }

    /// Recipient and body from a `sms:` / `smsto:` intent, consumed once by Dart.
    private var pendingCompose: Map<String, Any?>? = null

    /// A tapped notification waiting for the Dart side to ask for it (cold start).
    private var pendingOpen: Map<String, Any?>? = null

    /// Kept so a role request that the user answered can be reported back.
    private var smsChannelRef: MethodChannel? = null

    /// True between starting the system's "choose your SMS app" screen and the
    /// app coming back. Without this the app could not tell "the sheet never
    /// appeared" from "it appeared and was dismissed", which are the two things
    /// worth reporting.
    private var awaitingRoleChoice = false

    /// The `result` of one in-flight `saveFile` / `openFile` call, and which one.
    ///
    /// Kept as state because the Storage Access Framework answers through
    /// `onActivityResult`, not through the call that started it: the person spends
    /// as long as they like in their file manager, and the channel's `result` has to
    /// survive that. One at a time is the right limit — two pickers cannot be on
    /// screen at once, and a second call while this is set would otherwise leave the
    /// first one hanging forever, so it is refused instead.
    private var pendingFileResult: MethodChannel.Result? = null
    private var pendingFileKind: String? = null

    /// Bytes held between "the person picked where to save" and "write them".
    ///
    /// The picker has to run first and the write second, so the bytes wait here in
    /// between. There is no way around it that does not involve guessing a path,
    /// which is exactly what SAF exists to avoid.
    private var pendingSaveBytes: ByteArray? = null

    /// Receives [ACTION_DATA_CHANGED] while the activity exists and forwards it
    /// to Dart. Registered for the activity's lifetime (not the resumable state)
    /// so a change made while a dialog or the role screen is on top is not lost.
    private val dataChangedReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action == ACTION_DATA_CHANGED) {
                smsChannelRef?.invokeMethod("dataChanged", null)
            }
        }
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        requestHighestRefreshRate()
        captureComposeIntent(intent)
        captureOpenIntent(intent)
        try {
            val filter = IntentFilter(ACTION_DATA_CHANGED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(dataChangedReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(dataChangedReceiver, filter)
            }
        } catch (_: Exception) {
            // A missing receiver only costs an in-place refresh.
        }
    }

    override fun onDestroy() {
        try {
            unregisterReceiver(dataChangedReceiver)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    /**
     * Ask the window for the display mode with the highest refresh rate (120 Hz
     * and up on phones that support it). Android otherwise lets an app stay on
     * the 60 Hz default; this only expresses a preference and silently keeps the
     * default on a display that does not support anything faster.
     */
    private fun requestHighestRefreshRate() {
        try {
            @Suppress("DEPRECATION")
            val display = windowManager.defaultDisplay
            val best = display.supportedModes.maxByOrNull { it.refreshRate } ?: return
            if (best.refreshRate <= 60f) return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val lp = window.attributes
                lp.preferredDisplayModeId = best.modeId
                lp.preferredRefreshRate = best.refreshRate
                window.attributes = lp
            }
        } catch (_: Exception) {
            // A device that refuses the hint keeps its default refresh rate.
        }
    }

    override fun onResume() {
        super.onResume()
        BackgroundIngest.isForeground = true
        if (!awaitingRoleChoice) return
        awaitingRoleChoice = false
        // The user has been to the chooser and come back. Say what is true now:
        // the role either moved or it did not, and both are answers. This is the
        // fallback for a device that never delivers onActivityResult; the normal
        // path answers there first and clears [awaitingRoleChoice].
        reportRoleChoice()
    }

    override fun onPause() {
        super.onPause()
        BackgroundIngest.isForeground = false
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureComposeIntent(intent)
        captureOpenIntent(intent)
    }

    /**
     * The Storage Access Framework's answer to `saveFile` / `openFile`.
     *
     * Every branch ends in exactly one call on the pending `result`, because a
     * `result` that is never answered is indistinguishable from a hung screen — and
     * a cancelled picker is not an error: the person changed their mind, and the
     * screen says "Cancelled. Nothing was written." on a `null`, not on a failure.
     */
    @Deprecated("FlutterFragmentActivity routes the deprecated callback here")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            REQUEST_SAVE_BACKUP -> finishSave(resultCode, data)
            REQUEST_OPEN_BACKUP -> finishOpen(resultCode, data)
            SmsRoles.REQUEST_CODE_SMS_ROLE -> reportRoleChoice()
            else -> return
        }
    }

    /// The system's answer to the SMS-role request (or the return from an OEM
    /// fallback screen): tell Dart what Android actually did.
    ///
    /// Result code alone is not trusted — `isDefaultSmsApp` is the fact the rest
    /// of the app acts on, and some OEM skins answer with a result code that
    /// disagrees with the real holder.
    private fun reportRoleChoice() {
        awaitingRoleChoice = false
        smsChannelRef?.invokeMethod("roleRequestReturned", SmsRoles.roleResult(this))
    }

    /// Write the bytes that were held while the picker was open.
    private fun finishSave(resultCode: Int, data: Intent?) {
        val result = pendingFileResult ?: return
        val bytes = pendingSaveBytes
        clearPendingFile()
        pendingSaveBytes = null

        val uri: Uri? = if (resultCode == RESULT_OK) data?.data else null
        if (uri == null) {
            // Cancelled, or the provider handed back nothing. Both mean the same
            // thing to the owner and neither is a failure to report as one.
            result.success(null)
            return
        }
        if (bytes == null) {
            result.error("no_bytes", "There was nothing to write", null)
            return
        }
        try {
            // "w" truncates. A provider that only offers "wt" is rare; the fallback
            // is not worth a second code path, because a fresh document is empty by
            // definition and ACTION_CREATE_DOCUMENT never returns an existing file
            // the person did not choose to overwrite.
            val out = contentResolver.openOutputStream(uri, "wt")
                ?: contentResolver.openOutputStream(uri)
            if (out == null) {
                result.error(
                    "not_writable",
                    "That location does not accept files. Nothing was saved.",
                    null,
                )
                return
            }
            // `use` closes the stream even when the write throws: a half-written
            // backup that looks saved is the worst outcome this screen can produce,
            // and a `.sgrid` cut off mid-tag would only fail later, on the phone that
            // no longer has the original.
            out.use { stream ->
                stream.write(bytes)
                stream.flush()
            }
            val picked = readDocumentInfo(contentResolver, uri, "backup.sgrid")
            result.success(picked.name)
        } catch (error: Exception) {
            result.error(
                "write_failed",
                "The file could not be written. Nothing was saved.",
                null,
            )
        }
    }

    /// Read the chosen file back, refusing anything too large to hold.
    private fun finishOpen(resultCode: Int, data: Intent?) {
        val result = pendingFileResult ?: return
        clearPendingFile()

        val uri: Uri? = if (resultCode == RESULT_OK) data?.data else null
        if (uri == null) {
            result.success(null)
            return
        }
        try {
            val picked = readDocumentInfo(contentResolver, uri, "backup.sgrid")
            val tooLarge = BackupFiles.tooLargeReason(picked.size)
            if (tooLarge != null) {
                result.error("too_large", tooLarge, null)
                return
            }
            val bytes = try {
                readAllBytes(contentResolver, uri)
            } catch (_: BackupTooLargeException) {
                result.error("too_large", BackupFiles.tooLargeReason(BackupFiles.MAX_BYTES + 1), null)
                return
            }
            result.success(
                mapOf(
                    "name" to picked.name,
                    // Flutter hands a ByteArray to Dart as a typed list; naming it
                    // here keeps the Dart side from having to guess.
                    "bytes" to bytes,
                ),
            )
        } catch (error: Exception) {
            result.error(
                "read_failed",
                "That file could not be read. Nothing here was changed.",
                null,
            )
        }
    }

    /// Drop the in-flight call, so a later one is not refused as busy.
    private fun clearPendingFile() {
        pendingFileResult = null
        pendingFileKind = null
    }

    /// A message notification's tap carries the sender and timestamp of the SMS
    /// it announced. While Dart is attached it is pushed straight over the SMS
    /// channel; on a cold start it waits in [pendingOpen] until Dart asks.
    private fun captureOpenIntent(intent: Intent?) {
        if (intent == null) return
        val sender = intent.getStringExtra(Notifier.EXTRA_OPEN_SENDER) ?: return
        val date = intent.getLongExtra(Notifier.EXTRA_OPEN_DATE, 0L)
        val payload = mapOf<String, Any?>("sender" to sender, "date" to date)
        val channel = smsChannelRef
        if (channel != null) {
            try {
                channel.invokeMethod("openNotification", payload)
            } catch (_: Exception) {
                pendingOpen = payload
            }
        } else {
            pendingOpen = payload
        }
        // Consume it, so a rotation or later intent does not reopen the message.
        intent.removeExtra(Notifier.EXTRA_OPEN_SENDER)
        intent.removeExtra(Notifier.EXTRA_OPEN_DATE)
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
                        val beforeDate = call.argument<Long>("beforeDate")
                        val beforeId = call.argument<String>("beforeId")?.trim()?.toLongOrNull()
                        try {
                            result.success(
                                readMessages(INBOX_URI, limit, since, beforeDate, beforeId)
                            )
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
                        val beforeDate = call.argument<Long>("beforeDate")
                        val beforeId = call.argument<String>("beforeId")?.trim()?.toLongOrNull()
                        try {
                            result.success(
                                readMessages(OUTBOX_URI, limit, since, beforeDate, beforeId)
                            )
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
                    "drainPending" -> result.success(SmsBridge.drain(this))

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

                    // Other SMS-capable apps that still hold the SMS permission.
                    // Android delivers SMS_RECEIVED to every such app even when
                    // SMSGrid is the default, so one of them can still pop its own
                    // notification; Settings names them and offers the fix.
                    "otherSmsApps" -> {
                        result.success(otherSmsApps())
                    }

                    // Jump straight to another app's notification settings so the
                    // owner can silence a duplicate alerter in one tap.
                    "openAppNotificationSettings" -> {
                        val pkg = call.argument<String>("package") ?: ""
                        result.success(openAppNotificationSettings(pkg))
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

                    // Cold-start hand-off for a tapped message notification.
                    "consumeOpenIntent" -> {
                        result.success(pendingOpen)
                        pendingOpen = null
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
                        val limit = call.argument<Int>("limit") ?: 0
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

                    // Anything already waiting when one of these arrives would
                    // otherwise never be answered: a `result` that is dropped makes
                    // the Dart side await forever, and a screen stuck on "Working…"
                    // is worse than an error sentence.
                    "saveFile" -> {
                        val bytes = call.argument<ByteArray>("bytes")
                        val suggested = call.argument<String>("suggestedName")
                            ?: "smsgrid-backup.sgrid"
                        if (bytes == null) {
                            result.error("no_bytes", "There was nothing to write", null)
                            return@setMethodCallHandler
                        }
                        if (pendingFileResult != null) {
                            result.error(
                                "picker_busy",
                                "The file chooser is already open.",
                                null,
                            )
                            return@setMethodCallHandler
                        }
                        try {
                            pendingSaveBytes = bytes
                            pendingFileResult = result
                            pendingFileKind = "saveFile"
                            val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = BackupFiles.MIME
                                putExtra(Intent.EXTRA_TITLE, suggested)
                            }
                            startActivityForResult(intent, REQUEST_SAVE_BACKUP)
                        } catch (error: Exception) {
                            clearPendingFile()
                            pendingSaveBytes = null
                            result.error(
                                "picker_unavailable",
                                "This phone has no file chooser to save into.",
                                null,
                            )
                        }
                    }

                    "openFile" -> {
                        if (pendingFileResult != null) {
                            result.error(
                                "picker_busy",
                                "The file chooser is already open.",
                                null,
                            )
                            return@setMethodCallHandler
                        }
                        try {
                            pendingFileResult = result
                            pendingFileKind = "openFile"
                            // Two types, because a file that went through a share
                            // sheet, an email attachment or a zip can come back with
                            // a type no provider recognises as ours — and a `.sgrid`
                            // the owner can see in their file manager must be
                            // selectable, or the restore is unreachable for the one
                            // person who needs it.
                            val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = "*/*"
                                putExtra(Intent.EXTRA_MIME_TYPES, arrayOf(BackupFiles.MIME, "*/*"))
                            }
                            startActivityForResult(intent, REQUEST_OPEN_BACKUP)
                        } catch (error: Exception) {
                            clearPendingFile()
                            result.error(
                                "picker_unavailable",
                                "This phone has no file chooser to open a file with.",
                                null,
                            )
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

                    // The owner read the conversation in the app: drop its
                    // notification, or the shade keeps claiming it is unread.
                    "cancelConversation" -> {
                        Notifier.cancelConversation(this, call.argument<String>("sender") ?: "")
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

                    "notifyMessage" -> {
                        val sender = call.argument<String>("sender") ?: ""
                        val body = call.argument<String>("body") ?: ""
                        val date = call.argument<Number>("date")?.toLong() ?: System.currentTimeMillis()
                        val code = call.argument<String>("code") ?: ""
                        val expiresAt = call.argument<Number>("expiresAt")?.toLong() ?: 0L
                        try {
                            Notifier.message(this, sender, body, date, code, expiresAt)
                            result.success(null)
                        } catch (error: Exception) {
                            result.error("notify_failed", error.message, null)
                        }
                    }

                    "scheduleBackupReminder" -> {
                        val at = (call.argument<Number>("at"))?.toLong()
                        if (at != null) BackupReminder.schedule(this, at)
                        result.success(null)
                    }

                    "updateOtpWidget" -> {
                        OtpWidgetProvider.update(
                            this,
                            call.argument<String>("code").orEmpty(),
                            call.argument<String>("sender").orEmpty(),
                            call.argument<String>("purpose").orEmpty(),
                            (call.argument<Number>("expiresAt"))?.toLong() ?: 0L,
                        )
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
                        val code = call.argument<String>("code") ?: ""
                        val expiresAt = call.argument<Number>("expiresAt")?.toLong() ?: 0L
                        val sender = call.argument<String>("sender") ?: ""
                        try {
                            ReminderScheduler.showNow(this, id, title, body, channel, code, expiresAt, sender)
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

    /// Apps other than SMSGrid that claim to handle sms: links and still hold
    /// RECEIVE_SMS. Those keep receiving SMS_RECEIVED after SMSGrid becomes the
    /// default SMS app, so one of them (SMS Organizer, say) can still notify.
    private fun otherSmsApps(): List<Map<String, String>> {
        val out = ArrayList<Map<String, String>>()
        try {
            val pm = packageManager
            val intent = Intent(Intent.ACTION_SENDTO, Uri.parse("smsto:12345"))
            val seen = HashSet<String>()
            for (ri in pm.queryIntentActivities(intent, 0)) {
                val pkg = ri.activityInfo?.packageName ?: continue
                if (pkg == packageName || !seen.add(pkg)) continue
                val granted = try {
                    pm.checkPermission(android.Manifest.permission.RECEIVE_SMS, pkg) ==
                        PackageManager.PERMISSION_GRANTED
                } catch (_: Exception) {
                    false
                }
                if (!granted) continue
                val label = try {
                    pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
                } catch (_: Exception) {
                    pkg
                }
                out.add(mapOf("package" to pkg, "label" to label))
            }
        } catch (_: Exception) {
        }
        return out
    }

    /// Open Android's notification settings for [pkg]; false when it has none.
    private fun openAppNotificationSettings(pkg: String): Boolean {
        if (pkg.isBlank() || pkg == packageName) return false
        return try {
            startActivity(
                Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                    putExtra(Settings.EXTRA_APP_PACKAGE, pkg)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            )
            true
        } catch (_: Exception) {
            try {
                startActivity(
                    Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.parse("package:$pkg"),
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
                true
            } catch (_: Exception) {
                false
            }
        }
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
                while (cursor.moveToNext() && (limit <= 0 || out.size < limit)) {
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
    private fun readInbox(
        limit: Int,
        since: Long?,
        beforeDate: Long?,
        beforeId: Long?,
    ): List<Map<String, Any?>> = readMessages(INBOX_URI, limit, since, beforeDate, beforeId)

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
    private fun readMessages(
        uri: String,
        limit: Int,
        since: Long?,
        beforeDate: Long?,
        beforeId: Long?,
    ): List<Map<String, Any?>> {
        val projection = arrayOf("_id", "address", "body", "date", "read", "sub_id")
        // Pages are keyset on (date, _id), newest first: see SmsQuery. The order
        // carries the _id tie-breaker so rows sharing a timestamp keep a stable
        // page boundary.
        val (selection, selectionArgs) = SmsQuery.selection(since, beforeDate, beforeId)
        // The limit belongs in the URI query parameters, not glued onto the sort
        // order string — sortOrder is passed through to SQLite verbatim, and
        // building SQL by concatenation is how a limit becomes an injection point.
        val order = "date DESC, _id DESC"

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
            val simIndex = cursor.getColumnIndex("sub_id")

            while (cursor.moveToNext() && out.size < limit) {
                val address = cursor.getString(addressIndex) ?: ""
                val body = cursor.getString(bodyIndex) ?: ""
                if (body.isEmpty()) continue
                val label = if (simIndex >= 0 && !cursor.isNull(simIndex)) {
                    SimLabels.labelFor(this, cursor.getInt(simIndex))
                } else null
                out.add(
                    mapOf(
                        "id" to cursor.getLong(idIndex).toString(),
                        "address" to address,
                        "body" to body,
                        "date" to cursor.getLong(dateIndex),
                        "read" to (cursor.getInt(readIndex) == 1),
                        "sim" to label,
                    )
                )
            }
        } finally {
            cursor?.close()
        }
        return out
    }
}
