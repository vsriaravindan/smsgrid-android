package app.smsgrid.smsgrid

import android.content.Context

/**
 * Native mirror of the notification switches, quick replies and suppressed
 * senders. Receivers run with the app closed, so they cannot query Flutter
 * state; everything they need to decide whether to alert is copied here when a
 * setting changes and read synchronously at arrival time.
 */
object NotificationPolicy {
    private const val PREFS = "smsgrid_notify_policy"
    private const val KEY_MESSAGES = "messages"
    private const val KEY_OTP = "otp"
    private const val KEY_REMINDERS = "reminders"
    private const val KEY_BACKUP = "backup"
    private const val KEY_HIDE_CONTENT = "hide_content"
    private const val KEY_SUPPRESSED = "suppressed_senders"
    private const val KEY_QUICK_REPLIES = "quick_replies"

    private val DLT = Regex("^([A-Za-z]{2})-([A-Za-z0-9._&]+)(?:-([A-Za-z]))?$")
    private val PHONE_NOISE = Regex("[\\s()\\-.]")
    private val NOT_PHONE = Regex("[^0-9*]")
    private val MOBILE = Regex("^[6-9]\\d{9}$")

    private fun prefs(context: Context) = context.applicationContext
        .getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun setPolicy(
        context: Context,
        messages: Boolean,
        otp: Boolean,
        reminders: Boolean,
        backup: Boolean,
        hideContent: Boolean,
    ) {
        prefs(context).edit()
            .putBoolean(KEY_MESSAGES, messages)
            .putBoolean(KEY_OTP, otp)
            .putBoolean(KEY_REMINDERS, reminders)
            .putBoolean(KEY_BACKUP, backup)
            .putBoolean(KEY_HIDE_CONTENT, hideContent)
            .apply()
    }

    fun messagesEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_MESSAGES, true)

    fun otpEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_OTP, true) && messagesEnabled(context)

    fun remindersEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_REMINDERS, true) && messagesEnabled(context)

    fun backupEnabled(context: Context): Boolean =
        prefs(context).getBoolean(KEY_BACKUP, true) && messagesEnabled(context)

    fun hideContent(context: Context): Boolean =
        prefs(context).getBoolean(KEY_HIDE_CONTENT, false)

    fun setSuppressed(context: Context, keys: List<String>) {
        val json = org.json.JSONArray()
        keys.forEach { json.put(it) }
        prefs(context).edit().putString(KEY_SUPPRESSED, json.toString()).apply()
    }

    fun setQuickReplies(context: Context, replies: List<String>) {
        val json = org.json.JSONArray()
        replies.forEach { json.put(it) }
        prefs(context).edit().putString(KEY_QUICK_REPLIES, json.toString()).apply()
    }

    fun quickReplies(context: Context): List<String> {
        val raw = prefs(context).getString(KEY_QUICK_REPLIES, null) ?: return emptyList()
        return try {
            val arr = org.json.JSONArray(raw)
            (0 until arr.length()).mapNotNull { i ->
                arr.optString(i, "").trim().ifEmpty { null }
            }.take(8)
        } catch (_: Exception) {
            emptyList()
        }
    }

    /** True when this sender is muted or blocked and must not alert. */
    fun isSuppressed(context: Context, sender: String): Boolean {
        val raw = sender.trim()
        if (raw.isEmpty()) return false
        val rawJson = prefs(context).getString(KEY_SUPPRESSED, null) ?: return false
        return try {
            val arr = org.json.JSONArray(rawJson)
            val set = HashSet<String>()
            for (i in 0 until arr.length()) {
                val v = arr.optString(i, "")
                if (v.isNotEmpty()) set.add(v)
            }
            if (set.isEmpty()) return false
            val key = senderKey(raw)
            val digits = normalizeNumber(raw)
            set.contains(raw) || set.contains(key) ||
                (digits.length >= 10 && set.contains(digits))
        } catch (_: Exception) {
            false
        }
    }

    /** Mirrors `senderKey` in Dart so muted/blocked DLT brands match new routes. */
    fun senderKey(address: String): String {
        val raw = address.trim()
        if (raw.isEmpty()) return raw
        val dlt = DLT.matchEntire(raw)
        if (dlt != null) {
            val brand = dlt.groupValues[2]
            val category = dlt.groupValues[3]
            return if (category.isEmpty()) brand else "$brand-${category.uppercase()}"
        }
        return normalizeNumber(raw)
    }

    private fun normalizeNumber(raw: String): String {
        val digits = raw.replace(PHONE_NOISE, "").replace(NOT_PHONE, "")
        if (digits.contains('*')) return digits
        if (digits.isEmpty()) return raw
        if (digits.length == 12 && digits.startsWith("91")) {
            val rest = digits.substring(2)
            if (MOBILE.matches(rest)) return rest
        }
        if (digits.length == 11 && digits.startsWith("0")) {
            val rest = digits.substring(1)
            if (MOBILE.matches(rest)) return rest
        }
        return digits
    }
}
