package app.smsgrid.smsgrid

import org.junit.Assert.assertEquals
import org.junit.Test

/** Native quick-code detection for the instant notification's Copy code action. */
class OtpQuickTest {

    @Test
    fun findsCodesInTheRealBankAndAppWording() {
        assertEquals(
            "482913",
            OtpQuick.extract("482913 is your OTP for net banking login. Valid for 10 minutes."),
        )
        assertEquals(
            "173778",
            OtpQuick.extract(
                "173778 is your OTP to continue on BookMyShow. OTP is confidential. " +
                    "Do not share it with anyone."
            ),
        )
        assertEquals(
            "4775",
            OtpQuick.extract("Your OTP for Rajmarg Yatra is 4775 C-DAC"),
        )
        assertEquals(
            "474845",
            OtpQuick.extract("474845 is your District login code. 18IqcwYsOMq -DISTRICT"),
        )
        assertEquals(
            "812910",
            OtpQuick.extract(
                "Your secret OTP for Password Authentication on RailOne is 812910 for " +
                    "mobile no - 8610097064. OTP is valid for 10 mins."
            ),
        )
        assertEquals("482913", OtpQuick.extract("OTP: 482913"))
        assertEquals("482913", OtpQuick.extract("OTP 482913"))
    }

    @Test
    fun neverOffersAmountsIdsOrWarnings() {
        assertEquals(
            "",
            OtpQuick.extract(
                "Rs. 500 sent from a/c xx1547 on 29-Dec-26 to SIVASUBRAMANIYAN " +
                    "ATH-MANATHAN (UPI Ref: 660316944601). Not you? Call 08048329999 - slice"
            ),
        )
        assertEquals(
            "",
            OtpQuick.extract(
                "Your SBI credit card bill of Rs 12,480 is due on 15 Jan 2027. " +
                    "Pay now to avoid late fees."
            ),
        )
        assertEquals(
            "",
            OtpQuick.extract(
                "Never share your UPI PIN, ATM PIN, OTP, Password or bank details with " +
                    "anyone. Equitas Small Finance Bank never asks for them."
            ),
        )
        assertEquals(
            "",
            OtpQuick.extract(
                "Confirmed! Booking ID WPFJWG4 Click for ticket/s and other details: " +
                    "https://in.bookmyshow.com/BMSTNY/DvGw4CK26f - BookMyShow"
            ),
        )
    }
}
