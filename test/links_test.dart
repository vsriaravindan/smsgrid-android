/// Pure helpers for links and PNRs inside an SMS body.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/links.dart';

void main() {
  group('extractLinks', () {
    test('finds https, http and bare www links in order', () {
      const String body = 'Pay at https://pay.example.com/a?x=1 then see '
          'http://irctc.example.in/status and www.redbus.in/ticket.';
      expect(extractLinks(body), <String>[
        'https://pay.example.com/a?x=1',
        'http://irctc.example.in/status',
        'https://www.redbus.in/ticket',
      ]);
    });

    test('strips sentence punctuation and zero-width characters, dedupes', () {
      const String body = 'Ticket: https://www.irctc.co.in/nget/train-search.\u200B '
          'Again https://www.irctc.co.in/nget/train-search, thanks';
      expect(extractLinks(body),
          <String>['https://www.irctc.co.in/nget/train-search']);
    });

    test('plain text has no links', () {
      expect(extractLinks('PNR:5013063932,TRN:16866,DOJ:29-12-2026'),
          isEmpty);
    });
  });

  group('extractPnr', () {
    test('reads the compact IRCTC style', () {
      expect(extractPnr('PNR:5013063932,TRN:16866,DOJ:29-12-2026,Class:SL'),
          '5013063932');
    });

    test('reads spaced and labelled styles case-insensitively', () {
      expect(extractPnr('Dear Customer, pnr 5013063932; PA Insurance'), '5013063932');
      expect(extractPnr('Your PNR No. 4512879032 is confirmed'), '4512879032');
      expect(extractPnr('PNR-AB1234567 confirmed'), 'AB1234567');
    });

    test('returns null when the message has no PNR', () {
      expect(extractPnr('Rs 250 debited at SWIGGY'), isNull);
    });
  });

  test('pnrEnquiryUrl and linkHost', () {
    expect(pnrEnquiryUrl('5013063932'), contains('inputPnrNo=5013063932'));
    expect(linkHost('https://www.irctc.co.in/nget/train-search'), 'irctc.co.in');
    expect(linkHost('https://example.com'), 'example.com');
  });
}
