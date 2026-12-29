package app.smsgrid.smsgrid

/**
 * Finds a one-time code in a raw SMS body in native code, so the receiver can
 * put a "Copy code" action on the notification the instant the SMS lands —
 * before the headless Dart engine has parsed anything.
 *
 * Deliberately conservative: a code is only offered when the message itself
 * names an OTP / verification code / passcode / login code. That keeps promo
 * numbers, amounts and booking ids from being offered as a code. The Dart
 * parser remains the authority for storage (codes table, expiry, OTP widget);
 * this only drives the notification's quick action.
 */
object OtpQuick {

    private val gate = Regex(
        """\b(?:otp|passcode|verification\s+code|security\s+code|login\s+code|one[- ]time\s+(?:password|code))\b""",
        RegexOption.IGNORE_CASE,
    )

    private val patterns = listOf(
        // "482913 is your OTP for…", "474845 is your District login code"
        Regex(
            """\b(\d{4,8})\s+is\s+(?:your|the)\s+(?:[A-Za-z]+\s+){0,3}(?:otp|passcode|verification\s+code|security\s+code|login\s+code|code)\b""",
            RegexOption.IGNORE_CASE,
        ),
        // "Your OTP for X is 4775", "OTP: 482913", "OTP is 482913"
        Regex(
            """\b(?:otp|passcode|verification\s+code|security\s+code|login\s+code|one[- ]time\s+(?:password|code))\b[^.\n]{0,60}?(?:\bis\b|:|-)\s*(\d{4,8})\b""",
            RegexOption.IGNORE_CASE,
        ),
        // "OTP 482913"
        Regex(
            """\b(?:otp|passcode)\s*[:#-]?\s*(\d{4,8})\b""",
            RegexOption.IGNORE_CASE,
        ),
    )

    /** The code to offer, or "" when the message is not a code alert. */
    fun extract(body: String): String {
        if (body.isEmpty() || !gate.containsMatchIn(body)) return ""
        for (re in patterns) {
            val m = re.find(body) ?: continue
            val code = m.groupValues[1]
            if (code.length in 4..8) return code
        }
        return ""
    }
}
