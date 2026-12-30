/// Investment-order alerts: SIPs, mutual funds and stock buy/sell messages.
///
/// Microsoft SMS Organizer extracted investment orders into its Accounts tab.
/// SMSGrid keeps that on-device: the order is parsed from the bank/broker SMS
/// (amount, fund/company, units, NAV, buy or redeem) and shown with the money
/// movements, without any broker connection.
library;

import 'money.dart' show firstRupeeAmount;

class InvestmentOrder {
  const InvestmentOrder({
    required this.name,
    required this.kind,
    required this.action,
    required this.amount,
    this.units,
    this.nav,
  });

  final String name;

  /// sip | mutual_fund | stock | other
  final String kind;

  /// buy | redeem
  final String action;
  final double amount;
  final double? units;
  final double? nav;

  String get kindLabel => switch (kind) {
        'sip' => 'SIP',
        'mutual_fund' => 'Mutual fund',
        'stock' => 'Stock',
        _ => 'Investment',
      };
}

final RegExp _investWordRe = RegExp(
  r'\b(?:sip|systematic\s+investment|mutual\s+fund|mf\b|folio|nav\b|units?\b|'
  r'shares?\b|stocks?\b|equity|demat|nps\b|ppf\b|elss\b|etf\b)\b',
  caseSensitive: false,
);
final RegExp _redeemRe = RegExp(
  r'\b(?:redeem(?:ed|ption)?|sold|sell|withdraw(?:n|al)?|switch(?:ed)?\s+out)\b',
  caseSensitive: false,
);
final RegExp _sipRe = RegExp(r'\bsip\b|systematic\s+investment', caseSensitive: false);
final RegExp _stockRe = RegExp(
  r'\b(?:shares?|stocks?|equity|demat)\b',
  caseSensitive: false,
);
final RegExp _unitsRe = RegExp(
  r'(\d+(?:\.\d+)?)\s*(?:units?|shares?)\b',
  caseSensitive: false,
);
final RegExp _navRe = RegExp(
  r'\bNAV\b[^0-9]{0,12}(?:₹|rs\.?|inr)?\s*([0-9][0-9,]*(?:\.[0-9]{1,2})?)',
  caseSensitive: false,
);
final RegExp _nameAfterRe = RegExp(
  r'\b(?:in|into)\s+([A-Za-z][A-Za-z0-9&.\- ]{2,48}?)'
  r'(?=\s+(?:fund|scheme|plan|sip|mutual|has|have|is|was|by|via|from|worth|on)\b|[,.\n]|$)',
);
final RegExp _nameBeforeFundRe = RegExp(
  r'\b([A-Z][A-Za-z0-9&.\-]+(?:\s+[A-Z][A-Za-z0-9&.\-]+){0,4}\s+(?:Fund|SIP|ETF|Shares?))\b',
);

double? _numberFrom(String raw) =>
    double.tryParse(raw.replaceAll(',', '').trim());

InvestmentOrder? extractInvestment(String body, {String? sender}) {
  if (body.trim().isEmpty) return null;
  final double? amount = firstRupeeAmount(body);
  if (amount == null || amount <= 0 || amount > 100000000) return null;
  if (!_investWordRe.hasMatch(body)) return null;

  final String low = body.toLowerCase();
  final String kind = _sipRe.hasMatch(body)
      ? 'sip'
      : _stockRe.hasMatch(body)
          ? 'stock'
          : 'mutual_fund';
  final String action = _redeemRe.hasMatch(body) ? 'redeem' : 'buy';

  String? name;
  final RegExpMatch? after = _nameAfterRe.firstMatch(body);
  if (after != null) {
    final String candidate = after.group(1)!.trim();
    final String lower = candidate.toLowerCase();
    if (!<String>{
      'your account', 'your bank', 'your card', 'the fund', 'this scheme',
      'my account', 'the account', 'your sip', 'the sip', 'my sip',
    }.contains(lower) &&
        !RegExp(r'^(?:rs\.?|inr|₹|\d)', caseSensitive: false).hasMatch(candidate)) {
      name = candidate;
    }
  }
  if (name == null) {
    final RegExpMatch? before = _nameBeforeFundRe.firstMatch(body);
    if (before != null) {
      final String candidate = before.group(1)!.trim();
      final String lower = candidate.toLowerCase();
      if (!<String>{'your sip', 'the sip', 'my sip'}.contains(lower)) {
        name = candidate;
      }
    }
  }
  // A broker/AMC name often arrives in the SMS itself.
  if (name == null) {
    for (final String brand in <String>[
      'Zerodha', 'Groww', 'Upstox', 'Angel One', 'ICICI Direct', 'HDFC Securities',
      'Kotak Securities', 'Axis Direct', 'SBI Securities', 'Paytm Money', 'INDmoney',
      '5paisa', 'Dhan', 'Motilal Oswal', 'Sharekhan',
    ]) {
      if (low.contains(brand.toLowerCase())) {
        name = brand;
        break;
      }
    }
  }
  if (name == null && sender != null && sender.trim().isNotEmpty) {
    name = 'Investment';
  }
  if (name == null) return null;

  final double? units = _numberFrom(_unitsRe.firstMatch(body)?.group(1) ?? '');
  final double? nav = _numberFrom(_navRe.firstMatch(body)?.group(1) ?? '');
  return InvestmentOrder(
    name: name.replaceAll(RegExp(r'\s+'), ' ').trim(),
    kind: kind,
    action: action,
    amount: amount,
    units: units,
    nav: nav,
  );
}
