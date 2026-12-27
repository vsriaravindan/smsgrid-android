/// Jio daily-data parsing from the real English/Tamil JioPay wording.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:smsgrid/src/core/jio_data.dart';

void main() {
  group('parseJioDailyAlert', () {
    test('English 50% alert reads percentage and 2.5 GB daily quota', () {
      final JioDailyAlert? a = parseJioDailyAlert(
        'Data usage Alert!\n'
        '50% of your daily data used as of 03-Jun-26 15:10\n'
        'Jio Number: 8610097064\n'
        'Daily Quota: 2.50 GB\n'
        'For data saving tips: http://tiny.jio.com/Savingasm\n'
        'Track your data balance and usage: http://tiny.jio.com/mobile',
        receivedAt: 1000,
      );
      expect(a, isNotNull);
      expect(a!.percent, 50);
      expect(a.quotaGb, 2.5);
      expect(a.phone, '8610097064');
      expect(a.usedGb, closeTo(1.25, 0.0001));
      expect(a.remainingGb, closeTo(1.25, 0.0001));
      expect(a.fraction, 0.5);
    });

    test('English 90% alert with "Daily quota as per plan" reads 90', () {
      final JioDailyAlert? a = parseJioDailyAlert(
        'ATTENTION!\n'
        '90% of daily data used as on 03-Jun-26 21:36 !\n'
        'Jio Number : 8610097064 \n'
        'Daily quota as per plan :2.50 GB\n'
        'If you do not have additional data plan then your internet speed will be '
        'reduced once you exhaust 100% daily data quota',
        receivedAt: 1000,
      );
      expect(a, isNotNull);
      expect(a!.percent, 90);
      expect(a.quotaGb, 2.5);
    });

    test('English 100% exhaustion alert reads 100', () {
      final JioDailyAlert? a = parseJioDailyAlert(
        'ALERT!\n'
        '100% of daily data exhausted as on 03-Jun-26 23:31 !\n'
        'Jio Number : 8610097064 \n'
        'Daily quota as per plan : 2.50 GB\n'
        'Daily data quota will be restored on : 04-Jun-26 00:37\n'
        'If you do not have other data plan then your internet speed will now be '
        'reduced to 64 Kbps.',
        receivedAt: 1000,
      );
      expect(a, isNotNull);
      expect(a!.percent, 100);
      expect(a.quotaGb, 2.5);
      expect(a.remainingGb, 0);
    });

    test('Tamil 50%, 90% and 100% alerts all parse', () {
      final JioDailyAlert? fifty = parseJioDailyAlert(
        'டேட்டா பயன்பாடு எச்சரிக்கை!\n'
        '50% தினசரி டேட்டா 03-Jun-26 15:10 வரை பயன்படுத்தியது!\n'
        'Jio எண்: 8610097064 \n'
        'தினசரி டேட்டா ஒதுக்கீடு: 2.50 GB ',
        receivedAt: 1,
      );
      expect(fifty?.percent, 50);
      expect(fifty?.quotaGb, 2.5);

      final JioDailyAlert? ninety = parseJioDailyAlert(
        'எச்சரிக்கை! \n'
        '03-Jun-26 21:36 நேரப்படி 90% டேட்டா ஒதுக்கீட்டை பயன்படுத்திவிட்டீர்கள்.\n'
        'Jio எண்: 8610097064 \n'
        'திட்டத்தின் படி டேட்டா ஒதுக்கீடு: 2.50 GB\n'
        'உங்களிடம் வேறு டேட்டா திட்டம் இல்லையென்றால், 100% டேட்டா உபயோகத்திற்கு '
        'பிறகு உங்கள் இணைய வேகம் 64Kbpsக்கு குறைக்கப்படும்.',
        receivedAt: 2,
      );
      expect(ninety?.percent, 90);
      expect(ninety?.quotaGb, 2.5);

      final JioDailyAlert? hundred = parseJioDailyAlert(
        'எச்சரிக்கை! \n'
        '03-Jun-26 23:31 நேரப்படி 100% டேட்டா ஒதுக்கீட்டை பயன்படுத்திவிட்டீர்கள்.\n'
        'Jio எண்: 8610097064 \n'
        'திட்டத்தின் படி டேட்டா: 2.50 GB\n'
        '04-Jun-26 00:37 மணிநேரத்தில் தினசரி அதிவேக டேட்டா ஒதுக்கீடு மீட்டமைக்கப்படும்.',
        receivedAt: 3,
      );
      expect(hundred?.percent, 100);
      expect(hundred?.quotaGb, 2.5);
    });

    test('any percentage and any plan quota work — 80% with 1.5 GB, 2 GB', () {
      final JioDailyAlert? a = parseJioDailyAlert(
        'Data usage Alert!\n'
        '80% of your daily data used as of 03-Jun-26 15:10\n'
        'Jio Number: 8610097064\n'
        'Daily Quota: 1.50 GB',
        receivedAt: 1000,
      );
      expect(a?.percent, 80);
      expect(a?.quotaGb, 1.5);
      expect(a?.usedGb, closeTo(1.2, 0.0001));
      expect(a?.remainingGb, closeTo(0.3, 0.0001));

      final JioDailyAlert? b = parseJioDailyAlert(
        'You have used 80% of daily data quota as of 22-Dec-26 18:14. '
        'Jio Number: 8610097064 Daily Data Quota: 2.00 GB',
        receivedAt: 1000,
      );
      expect(b?.percent, 80);
      expect(b?.quotaGb, 2.0);
      expect(gbLabel(2.0), '2 GB');
      expect(gbLabel(1.5), '1.5 GB');
    });

    test('total-data-pack alerts are not daily alerts', () {
      expect(
        parseJioDailyAlert(
          'DATA Usage Alert!\n'
          'You have used 50% of available data as of 05-Dec-26 19:24.\n'
          'Jio Number: 8610097064\n'
          'Plan: Rs149_10GB_JHSMobile\n'
          'Total Data Quota: 10.00 GB\n'
          'Remaining Data: 4.82 GB\n'
          'Plan Validity: 13-Dec-26 21:00',
          receivedAt: 1000,
        ),
        isNull,
      );
      expect(
        parseJioDailyAlert(
          'டேட்டா பயன்பாட்டு எச்சரிக்கை!\n'
          'நீங்கள் 05-Dec-26 19:24 வரை கிடைக்கும் டேட்டாவில் 50% பயன்படுத்தியுள்ளீர்கள்.\n'
          'Jio எண்: 8610097064\n'
          'பிளான்: Rs149_10GB_JHSMobile\n'
          'மொத்த டேட்டா கோட்டா: 10.00 GB\n'
          'மீதமுள்ள டேட்டா: 4.82 GB',
          receivedAt: 1000,
        ),
        isNull,
      );
    });

    test('recharges and unrelated texts are ignored', () {
      expect(
        parseJioDailyAlert(
          'வெற்றிகரமாக ரீசார்ஜ் செய்யப்பட்டது!\n'
          'திட்டத்தின் பெயர் : 149.00\n'
          'Jio எண் : 8610097064\n'
          'Benefits: 1) 10 GB 4G/5G Data thereafter unlimited at 64 kbps',
          receivedAt: 1000,
        ),
        isNull,
      );
      expect(
        parseJioDailyAlert(
          'Your OTP is 123456 for Jio login. Valid for 5 minutes.',
          receivedAt: 1000,
        ),
        isNull,
      );
    });
  });

  group('summarizeJioData', () {
    final int now = DateTime(2026, 12, 24, 20).millisecondsSinceEpoch;

    JioDailyAlert alert(int at, int pct, {double quota = 2.5, int id = 0}) =>
        JioDailyAlert(
          receivedAt: at,
          percent: pct,
          quotaGb: quota,
          messageId: id,
        );

    test('today follows the newest message and English/Tamil twins count once', () {
      final JioDataSummary s = summarizeJioData(<JioDailyAlert>[
        alert(DateTime(2026, 12, 24, 15, 10).millisecondsSinceEpoch, 50, id: 1),
        alert(DateTime(2026, 12, 24, 15, 10).millisecondsSinceEpoch, 50, id: 2),
        alert(DateTime(2026, 12, 24, 21, 36).millisecondsSinceEpoch, 90, id: 3),
      ], nowMs: now);
      expect(s.hasData, isTrue);
      expect(s.today, isNotNull);
      expect(s.percent, 90);
      expect(s.usedGb, closeTo(2.25, 0.0001));
      expect(s.remainingGb, closeTo(0.25, 0.0001));
      expect(s.fraction, 0.9);
      expect(s.days.first.alertCount, 3);
      expect(s.days.first.latest.percent, 90);
    });

    test('yesterday remains history and the bar is empty after reset', () {
      final JioDataSummary s = summarizeJioData(<JioDailyAlert>[
        alert(DateTime(2026, 12, 23, 15).millisecondsSinceEpoch, 50, id: 1),
        alert(DateTime(2026, 12, 23, 23, 31).millisecondsSinceEpoch, 100, id: 2),
        alert(DateTime(2026, 12, 22, 18).millisecondsSinceEpoch, 90, quota: 1.5, id: 3),
      ], nowMs: now);
      expect(s.today, isNull);
      expect(s.percent, 0);
      expect(s.fraction, 0);
      expect(s.quotaGb, 2.5,
          reason: 'with no alert today the latest known plan quota is shown');
      expect(s.last?.percent, 100);
      expect(s.days, hasLength(2));
      expect(s.days.first.latest.percent, 100);
      expect(s.days.last.latest.quotaGb, 1.5);
    });

    test('a different plan quota on today wins over the old plan', () {
      final JioDataSummary s = summarizeJioData(<JioDailyAlert>[
        alert(DateTime(2026, 12, 22, 18).millisecondsSinceEpoch, 50, quota: 2.5),
        alert(DateTime(2026, 12, 24, 9).millisecondsSinceEpoch, 50, quota: 1.5),
      ], nowMs: now);
      expect(s.quotaGb, 1.5);
      expect(s.quotaLabel, '1.5 GB');
      expect(s.usedGb, closeTo(0.75, 0.0001));
    });

    test('empty input is an empty summary', () {
      final JioDataSummary s = summarizeJioData(const <JioDailyAlert>[], nowMs: now);
      expect(s.hasData, isFalse);
      expect(s.today, isNull);
      expect(s.last, isNull);
      expect(s.quotaGb, isNull);
    });
  });
}
