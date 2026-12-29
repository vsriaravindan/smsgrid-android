/// Booking/outing extraction against the owner's real backup messages
/// (BookMyShow, District, RedBus, TicketNew, IRCTC UTS) and the noise around
/// them (OTPs, promos, cancellations).
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:smsgrid/src/core/bookings.dart';

void main() {
  // The backup was exported 2026-12-12; parse relative to it so "future" dates
  // stay deterministic.
  final int exported = DateTime.utc(2026, 12, 12, 6).millisecondsSinceEpoch;

  Booking? parse(String sender, String body) =>
      extractBooking(sender: sender, body: body, nowMs: exported);

  group('BookMyShow', () {
    test('confirmed booking with a booking id and link', () {
      final Booking? b = parse(
        'AX-BMSHOW-S',
        'Confirmed! Booking ID WPFJWG4 Click for ticket/s and other details:'
            'https://in.bookmyshow.com/BMSTNY/DvGw4CK26f - BookMyShow',
      );
      expect(b, isNotNull);
      expect(b!.brand, 'BookMyShow');
      expect(b.category, 'movie');
      expect(b.ref, 'WPFJWG4');
      expect(b.title, 'BookMyShow · Booking ID WPFJWG4');
      expect(b.url, 'https://in.bookmyshow.com/BMSTNY/DvGw4CK26f');
      expect(b.eventAt, isNull);
    });

    test('F&B order id is shown as the detail', () {
      final Booking? b = parse(
        'VA-BMSHOW-S',
        'Confirmed! Booking ID WLTDW5P; F&B Order ID 1991769 Click for ticket/s, '
            'offers and details:https://in.bookmyshow.com/BMSTNY/uO0qAtCMdz - BookMyShow',
      );
      expect(b!.ref, 'WLTDW5P');
      expect(b.detail, 'F&B order #1991769');
    });

    test('the same booking texted by two short codes is one booking', () {
      const String body =
          'Confirmed! Booking ID WLTDW5P; F&B Order ID 1991769 Click for ticket/s, '
          'offers and details:https://in.bookmyshow.com/BMSTNY/uO0qAtCMdz - BookMyShow';
      final Booking? a = parse('VA-BMSHOW-S', body);
      final Booking? b = parse('JD-BMSHOW-S', body);
      expect(a!.fingerprint, b!.fingerprint);
    });

    test('a BookMyShow OTP is not a booking', () {
      expect(
        parse('VM-BMSHOW-T',
            '173778 is your OTP to continue on BookMyShow. OTP is confidential. '
                'Do not share it with anyone. BookMyShow will never ask for it.  /GTvgWSS8DQ'),
        isNull,
      );
    });

    test('a stated show date becomes eventAt', () {
      final Booking? b = parse(
        'AX-BMSHOW-S',
        'Confirmed! Booking ID QWE1234 Show on 20 Dec 2026 7:30 PM at PVR: '
            'https://in.bookmyshow.com/BMSTNY/abc - BookMyShow',
      );
      expect(b, isNotNull);
      expect(b!.eventAt, isNotNull);
      expect(b.eventAt!, greaterThan(exported));
    });
  });

  group('RedBus', () {
    test('trip invoice names the route and link', () {
      final Booking? b = parse(
        'JX-REDBUS-P',
        'Thank you for choosing redBus for your trip from Chennai to Thanjavur. '
            'Click here to access the GST invoice for your trip https://s.redbus.com/?KRswtc0',
      );
      expect(b, isNotNull);
      expect(b!.brand, 'RedBus');
      expect(b.category, 'bus');
      expect(b.from, 'Chennai');
      expect(b.to, 'Thanjavur');
      expect(b.detail, 'Chennai → Thanjavur');
      expect(b.url, 'https://s.redbus.com/?KRswtc0');
      expect(b.eventAt, isNull);
    });

    test('the wallet promotion is not a booking', () {
      expect(
        parse('VM-REDBUS-P',
            'Hey! Do not let the money waiting in your redBus wallet go to waste. '
                'Book a trip now and save BIG! u3.mnge.co/JXZw4w8 Team redBus'),
        isNull,
      );
    });
  });

  group('District', () {
    test('food order confirmation carries the order id and merchant', () {
      final Booking? b = parse(
        'VA-DSTRKT-S',
        'Food Order: Your order ID 154 from Vetri E-Square - Thanjavur is confirmed. '
            'Note: . Thank you -DISTRICT',
      );
      expect(b, isNotNull);
      expect(b!.brand, 'District');
      expect(b.category, 'food');
      expect(b.ref, '154');
      expect(b.detail, 'Vetri E-Square - Thanjavur');
    });

    test('login code and wallet balance are not bookings', () {
      expect(parse('CP-DSTRKT-S', '474845 is your District login code. 18IqcwYsOMq -DISTRICT'), isNull);
      expect(
        parse('CP-DSTRKT-S',
            'Payment of Rs. 1,000.00 from District Money Balance is successful. '
                'Updated balance: Rs. 0.00. Contact support@district.in for queries. -DISTRICT'),
        isNull,
      );
      expect(parse('CP-DSTRKT-S', 'Your OTP for logging into Ticketnew is 107828. -DISTRICT'), isNull);
    });
  });

  group('TicketNew', () {
    test('food order confirmation', () {
      final Booking? b = parse(
        'VD-TKTNEW-S',
        'Hi, your food order for Vetri E-Square - Thanjavur is confirmed. Order No:894, '
            'Total: Rs.100. Details: fborder.ticketnew.com/invoice/84b3869b '
            '- Ticketnew',
      );
      expect(b, isNotNull);
      expect(b!.brand, 'TicketNew');
      expect(b.category, 'food');
      expect(b.ref, '894');
      expect(b.detail, 'Vetri E-Square - Thanjavur');
    });

    test('verification code is not a booking', () {
      expect(
        parse('VD-TKTNEW-S',
            "[TicketNew] 4088 is your verification code. The code is valid within 60 min. Don't share it with others.- -Ticketnew"),
        isNull,
      );
    });
  });

  group('IRCTC', () {
    test('UTS unreserved ticket reference becomes a booking', () {
      final Booking? b = parse(
        'JX-IRSMSa-S',
        'Unreserved Ticket with Reference ID 5681238826374293 is booked. Please check My '
            'Bookings to get ticket details. This message does not provide authorisation to travel.IR-CRIS',
      );
      expect(b, isNotNull);
      expect(b!.brand, 'IRCTC UTS');
      expect(b.category, 'train');
      expect(b.ref, '5681238826374293');
      expect(b.title, 'IRCTC UTS · 5681238826374293');
    });

    test('cancelled ticket, RWallet and OTP are not bookings', () {
      expect(parse('JD-IRCTCi-S', 'PNR 4242988187 ticket cancelled. Amt 80 will be refunded within 3-4 days.-IRCTC'),
          isNull);
      expect(parse('JM-IRSMSa-S', 'Rs.198.15 debited from your RWallet Account on Jun 26 2026 11:12AM . Available Balance Rs.1.62. Indian Railway'),
          isNull);
      expect(parse('JD-IRSMSa-S', '<#> Your One-Time Password(OTP) for UTS Mobile Ticket is 5287 CRIS/UTS vDCETbbqddr'), isNull);
    });
  });

  group('other travel apps', () {
    test('AbhiBus booking with a reference is recognised; a promo is not', () {
      final Booking? b = parse('VM-ABHIBUS', 'Your AbhiBus booking is confirmed. Booking ID AB123456. Happy journey!');
      expect(b, isNotNull);
      expect(b!.brand, 'AbhiBus');
      expect(b.category, 'bus');
      expect(b.ref, 'AB123456');
      expect(parse('VM-ABHIBUS', 'AbhiBus mega sale! Get 20% off on all bus tickets. Book now!'), isNull);
    });
  });
}
