package app.smsgrid.smsgrid

/**
 * Finds a one-time code in a raw SMS body in native code, so the receiver can
 * post the OTP card with Copy / Mark read and the real expiry the instant the
 * SMS lands — before the headless Dart engine parses anything.
 *
 * The gate matches the Dart extractor's vocabulary (otp, o.t.p, password,
 * passcode, verification code/number, security code, auth code, login code,
 * one-time password/passcode/code) so a code the inbox banner can copy is also
 * offered in the notification. The Dart parser remains the authority for
 * storage, purpose and the OTP widget.
 */
object OtpQuick {

    data class Otp(val code: String, val expiresAt: Long)

    private val gate = Regex(
        """\b(?:otp|o\.t\.p|one[\s-]?time[\s-]?(?:pass(?:word|code)?|password)|verification\s+(?:code|number)|security\s+code|passcode|auth(?:entication)?\s+code|login\s+code|password)\b""",
        RegexOption.IGNORE_CASE,
    )

    private val patterns = listOf(
        // "482913 is your OTP for…", "474845 is your District login code"
        Regex(
            """\b(\d{4,8})\s+is\s+(?:(?:your|the)\s+)?(?:[A-Za-z-]+\s+){0,4}(?:otp|o\.t\.p|passcode|password|verification\s+(?:code|number)|security\s+code|auth(?:entication)?\s+code|login\s+code|one[\s-]?time\s+(?:pass(?:word|code)?|code)|code)\b""",
            RegexOption.IGNORE_CASE,
        ),
        // "Your OTP for X is 4775", "OTP: 482913", "OTP is 482913"
        Regex(
            """\b(?:otp|o\.t\.p|passcode|password|verification\s+(?:code|number)|security\s+code|auth(?:entication)?\s+code|login\s+code|one[\s-]?time\s+(?:pass(?:word|code)?|password|code))\b[^.\n]{0,60}?(?:\bis\b|:|-)\s*(\d{4,8})\b""",
            RegexOption.IGNORE_CASE,
        ),
        // "OTP 482913"
        Regex(
            """\b(?:otp|o\.t\.p|passcode|password)\s*[:#-]?\s*(\d{4,8})\b""",
            RegexOption.IGNORE_CASE,
        ),
        // "Code: 482913" with a 4/6-digit token (matches Dart's weaker bare-code
        // rule so a bare-code SMS still gets the copy action).
        Regex(
            """\bcode\b[^.\n]{0,30}?[:#-]?\s*(\d{4}|\d{6})\b""",
            RegexOption.IGNORE_CASE,
        ),
    )

    private val durationRe = Regex(
        """\b(?:valid|expires?|expiry)\b[^.\n]{0,20}?\b(?:for|in|within)\s*(\d{1,3})\s*(minutes?|mins?|hours?|hrs?)\b""",
        RegexOption.IGNORE_CASE,
    )
    private val clockRe = Regex(
        """\b(?:valid\s+(?:till|until|upto|up\s+to)|expires?\s+(?:at|by))\s*(\d{1,2})[:.](\d{2})\s*(am|pm)?\b""",
        RegexOption.IGNORE_CASE,
    )
    private val yearLike = (1990..2100).map { it.toString() }.toSet()

    /** The code to offer, or "" when the message is not a code alert. */
    fun extract(body: String): String = find(body, System.currentTimeMillis())?.code ?: ""

    /** Code plus a real expiry parsed from the SMS, defaulting to 10 minutes. */
    fun find(body: String, nowMs: Long = System.currentTimeMillis()): Otp? {
        if (body.isEmpty() || !gate.containsMatchIn(body)) return null
        var code = ""
        for (re in patterns) {
            val m = re.find(body) ?: continue
            val candidate = m.groupValues[1]
            if (candidate.length !in 4..8) continue
            if (yearLike.contains(candidate)) continue
            code = candidate
            break
        }
        if (code.isEmpty()) return null
        val expiry = expiryOf(body, nowMs)
        return Otp(code, expiry)
    }

    private fun expiryOf(body: String, nowMs: Long): Long {
        val duration = durationRe.find(body)
        if (duration != null) {
            val n = duration.groupValues[1].toLongOrNull() ?: 0L
            val unit = duration.groupValues[2].lowercase()
            val ms = if (unit.startsWith("h")) n * 60L * 60_000L else n * 60_000L
            if (ms in 30_000L..(24L * 60L * 60_000L)) return nowMs + ms
        }
        val clock = clockRe.find(body)
        if (clock != null) {
            val hhRaw = clock.groupValues[1].toIntOrNull() ?: -1
            val mm = clock.groupValues[2].toIntOrNull() ?: -1
            if (hhRaw in 0..23 && mm in 0..59) {
                var hh = hhRaw
                val mer = clock.groupValues[3].lowercase()
                if (mer == "pm" && hh < 12) hh += 12
                if (mer == "am" && hh == 12) hh = 0
                val cal = java.util.Calendar.getInstance()
                cal.timeInMillis = nowMs
                cal.set(java.util.Calendar.HOUR_OF_DAY, hh)
                cal.set(java.util.Calendar.MINUTE, mm)
                cal.set(java.util.Calendar.SECOND, 0)
                cal.set(java.util.Calendar.MILLISECOND, 0)
                var target = cal.timeInMillis
                // An IST-printed clock is stored as a wall time in the SMS. If
                // it already passed by more than a few minutes, assume tomorrow.
                if (target < nowMs - 5 * 60_000L) target += 24L * 60L * 60_000L
                if (target > nowMs + 24L * 60L * 60_000L) return nowMs + 10L * 60_000L
                return target
            }
        }
        return nowMs + 10L * 60_000L
    }
}
