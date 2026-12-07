"""Dump golden classification + extraction output for the Dart port to match.

The Python classifier and extractor already work and are covered by 184 tests.
The Android app re-implements them in Dart. Rather than trust a hand-port, this
writes the exact expected output for every seed message (plus a set of tricky
hand-written cases), and a Dart test asserts the port reproduces it byte for byte.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

REPO = Path("/home/ubuntu/projects/app")
sys.path.insert(0, str(REPO))

from smsgrid import extract as extract_mod
from smsgrid import rules

OUT = Path("/home/ubuntu/projects/smsgrid-app/test/fixtures/golden.json")

# Fixed clock so date-derived fields (expiry, due dates) are reproducible.
NOW_MS = 1765000000000  # 2025-12-06T06:26:40Z

TRICKY = [
    # sender-only classification
    ("VM-HDFCBANK", ""),
    ("AD-AMAZON", ""),
    ("VM-SBIINB", ""),
    ("+919845012345", ""),
    ("", ""),
    # codes
    ("VM-HDFCBANK", "123456 is your OTP for HDFC Bank NetBanking login. Valid for 10 minutes."),
    ("VM-ICICIBANK", "Your OTP is 483920. Do not share it with anyone. Valid for 5 mins."),
    ("AD-SCAM", "You have won Rs 25,00,000! Verify code 998877 to claim your prize now."),
    ("VM-SBIINB", "OTP 774411 for txn of Rs 2,499 on 06-12-2026 at 21:40. Avl Bal 12,345.67."),
    # transactions
    ("VM-HDFCBANK", "Rs 1,499.00 debited from A/c XX4321 on 06-12-26 to VPA swiggy@ybl. Avl Bal INR 21,408.53."),
    ("VM-ICICIBANK", "Rs 5,000.00 credited to A/c XX8891. Avl Bal INR 26,408.53."),
    ("VM-KOTAKB", "Rs 250.00 debited from your ICICI Bank A/c XX1234. Avl Bal INR 58,120.45."),
    ("VM-AXISBK", "Rs 500.00 debited from A/c XX1111. Rs 500.00 credited back to A/c XX1111."),
    ("VM-HDFCBANK", "Rs 899 spent on your Kotak Debit Card at CROMA. Avl Bal 45,000."),
    ("AD-NETFLIX", "Your Netflix plan renews on 09 Dec."),
    # reminders
    ("AD-BESCOM", "Your electricity bill of Rs 1,240 is due on 15-12-2026. Pay now to avoid disconnection."),
    ("AD-IRCTC", "Your train 12627 Karnataka Express departs from SBC on 12-12-2026 at 19:20. PNR 4521876301."),
    ("AD-INDIGO", "Your flight 6E-2043 from BLR to DEL departs 14-12-2026 at 06:45. Web check-in open."),
    ("+919845012345", "Reached home. Will call you after dinner."),
    # deliveries
    ("AD-EKART", "Your Flipkart order shipped via Ekart. Tracking ID FMPC2041883210. Expected delivery tomorrow."),
    ("AD-BLUEDART", "Your Bluedart shipment 78123456 from Myntra has been delivered. Thank you."),
    ("AD-AMAZON", "Your Amazon package with OTP 8842 will be delivered today."),
    # promo / spam
    ("AD-MYNTRA", "FLAT 50% OFF. Use code SAVE50. Limited period offer."),
    ("AD-SCAM", "Dear customer, your KYC is pending and your account will be blocked. Share OTP now."),
    ("AD-OLACABS", "Your Ola Auto is arriving in 3 mins. OTP 4821. Vehicle KA05 HJ 4421"),
]


def main() -> int:
    seed = json.loads((REPO / "smsgrid/data/seed.json").read_text())
    rows = seed["messages"] if isinstance(seed, dict) else seed

    cases = []
    seen = set()
    for item in rows:
        sender = item.get("sender") or ""
        body = item.get("body") or ""
        key = (sender, body)
        if key in seen:
            continue
        seen.add(key)
        cases.append((sender, body))
    for pair in TRICKY:
        if pair not in seen:
            seen.add(pair)
            cases.append(pair)

    records = []
    for sender, body in cases:
        classification = rules.classify(sender, body)
        entities = extract_mod.extract(body, classification["category"], NOW_MS)
        records.append(
            {
                "sender": sender,
                "body": body,
                "category": classification["category"],
                "confidence": round(float(classification["confidence"]), 6),
                "codes": [
                    {
                        "code": c.get("code"),
                        "purpose": c.get("purpose"),
                        "expires_at": c.get("expires_at"),
                    }
                    for c in entities["codes"]
                ],
                "transaction": (
                    None
                    if not entities["transaction"]
                    else {
                        "direction": entities["transaction"].get("direction"),
                        "amount": entities["transaction"].get("amount"),
                        "balance": entities["transaction"].get("balance"),
                        "account": entities["transaction"].get("account"),
                        "merchant": entities["transaction"].get("merchant"),
                        "category": entities["transaction"].get("category"),
                    }
                ),
                "reminder": (
                    None
                    if not entities["reminder"]
                    else {
                        "kind": entities["reminder"].get("kind"),
                        "title": entities["reminder"].get("title"),
                        "amount": entities["reminder"].get("amount"),
                        "due_at": entities["reminder"].get("due_at"),
                    }
                ),
                "delivery": (
                    None
                    if not entities["delivery"]
                    else {
                        "courier": entities["delivery"].get("courier"),
                        "tracking_id": entities["delivery"].get("tracking_id"),
                        "status": entities["delivery"].get("status"),
                    }
                ),
            }
        )

    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(
        json.dumps({"now_ms": NOW_MS, "cases": records}, indent=1, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(f"wrote {len(records)} golden cases -> {OUT} ({OUT.stat().st_size} bytes)")

    # A quick census so the port has meaningful coverage rather than all-personal.
    from collections import Counter

    print("categories:", dict(Counter(r["category"] for r in records)))
    print("with code:", sum(1 for r in records if r["codes"]))
    print("with txn:", sum(1 for r in records if r["transaction"]))
    print("with reminder:", sum(1 for r in records if r["reminder"]))
    print("with delivery:", sum(1 for r in records if r["delivery"]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
