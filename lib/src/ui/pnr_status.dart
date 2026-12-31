/// PNR Status action shared by the Tracker trip card and the Inbox journey
/// banner: sends `PNR <number>` to 139 (Indian Railways) after the owner agrees,
/// and shows when the status was last checked.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/links.dart' show extractPnr;
import '../core/sms_plans.dart';
import 'format.dart';

/// The PNR stored on a reminder row.
String? pnrOfRow(Map<String, Object?> row) {
  final String ref = '${row['ref_no'] ?? ''}'.trim();
  if (ref.isNotEmpty) return ref;
  return extractPnr('${row['notes'] ?? ''}') ??
      extractPnr('${row['title'] ?? ''}');
}

/// The line shown beside the PNR Status button: the latest current status when
/// one is known ("Current status: Confirmed"), never a stale original waitlist
/// once the 139 reply has confirmed the seat. Falls back to the original booking
/// status only when no current status was parsed.
String? currentStatusText(Map<String, Object?> row) {
  final String current = '${row['ticket_status'] ?? ''}'.trim();
  if (current.isNotEmpty) return 'Current status: $current';
  final String booking = '${row['booking_status'] ?? ''}'.trim();
  if (booking.isNotEmpty) return 'Booking status: $booking';
  return null;
}

String pnrCheckedLabel(int epochMs) =>
    'Status last checked on ${istDateLabel(epochMs)}';

/// The result of the confirmation dialog: whether to send, and whether the
/// owner ticked "Remember my choice".
class PnrStatusConfirmResult {
  const PnrStatusConfirmResult({required this.send, this.remember = false});
  final bool send;
  final bool remember;
}

/// True when the owner already chose "Remember my choice" for this exact
/// operator/plan/free-SMS advice. A changed plan or SMS allowance shows the
/// confirmation again, so a remembered tap can never hide a new charge.
bool pnrConfirmRemembered({
  required String? savedChoice,
  required String? savedState,
  required SmsPlanAdvice advice,
}) {
  return savedChoice == '1' && savedState == advice.rememberKey;
}

/// Confirmation shown before sending to 139 when SMSGrid owns the SMS role.
/// The advice box replaces a blanket "may cause charges" warning with the
/// owner's own plan: free SMS within India when the plan includes it, otherwise
/// standard SMS charges.
class PnrStatusConfirmDialog extends StatefulWidget {
  const PnrStatusConfirmDialog({super.key, required this.advice});

  final SmsPlanAdvice advice;

  @override
  State<PnrStatusConfirmDialog> createState() => _PnrStatusConfirmDialogState();
}

class _PnrStatusConfirmDialogState extends State<PnrStatusConfirmDialog> {
  bool _remember = false;

  @override
  Widget build(BuildContext context) {
    final SmsPlanAdvice advice = widget.advice;
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    final Color accent = advice.hasFreeSms
        ? (dark ? Colors.green.shade300 : Colors.green.shade700)
        : Colors.amber.shade600;
    final Color muted = Theme.of(context)
        .colorScheme
        .onSurface
        .withValues(alpha: 0.68);
    final String? summary = advice.summary;
    final String? allowance = advice.allowanceSentence;
    final String source = advice.sourceNote;
    final List<String> planParts =
        (advice.planLabel ?? '').split(' · ').where((String s) => s.isNotEmpty).toList();
    final String? planName = planParts.isEmpty ? null : planParts.first;
    final String? planBenefits =
        planParts.length > 1 ? planParts.skip(1).join(' · ') : null;

    return AlertDialog(
      title: const Text('SMSGrid wants to send one message to 139.'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: accent.withValues(alpha: 0.35)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  advice.hasFreeSms
                      ? Icons.check_circle_outline
                      : Icons.paid_outlined,
                  size: 22,
                  color: accent,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        advice.headline,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: accent,
                        ),
                      ),
                      if (summary != null) ...<Widget>[
                        const SizedBox(height: 4),
                        Text(
                          summary,
                          style: const TextStyle(fontSize: 13, height: 1.35),
                        ),
                      ],
                      if (planName != null) ...<Widget>[
                        const SizedBox(height: 8),
                        Text(
                          planName,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (planBenefits != null)
                          Text(
                            planBenefits,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                      ],
                      if (allowance != null) ...<Widget>[
                        const SizedBox(height: 2),
                        Text(
                          allowance,
                          style: const TextStyle(fontSize: 13, height: 1.35),
                        ),
                      ],
                      if (source.isNotEmpty) ...<Widget>[
                        const SizedBox(height: 6),
                        Text(
                          source,
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.3,
                            color: muted,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          CheckboxListTile(
            value: _remember,
            onChanged: (bool? v) => setState(() => _remember = v ?? false),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
            title: const Text('Remember my choice'),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(
            const PnrStatusConfirmResult(send: false),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            PnrStatusConfirmResult(send: true, remember: _remember),
          ),
          child: const Text('Send'),
        ),
      ],
    );
  }
}

/// Confirm (when SMSGrid is the default SMS app, no system prompt appears) and
/// send the PNR status request. Returns true when the request was sent.
Future<bool> requestPnrStatus(
  BuildContext context,
  AppState state,
  Map<String, Object?> row,
) async {
  final String? pnr = pnrOfRow(row);
  if (pnr == null || pnr.isEmpty) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        const SnackBar(content: Text('No PNR found for this booking')),
      );
    }
    return false;
  }
  final int reminderId = ((row['id'] as num?) ?? 0).toInt();
  final SmsPlanAdvice advice = await state.pnrSmsAdvice();
  final String savedChoice =
      await state.store.getSetting('pnr_send_remember') ?? '';
  final String savedState =
      await state.store.getSetting('pnr_send_remember_state') ?? '';
  final bool skipConfirm = pnrConfirmRemembered(
    savedChoice: savedChoice,
    savedState: savedState,
    advice: advice,
  );
  if (state.isDefaultSmsApp && !skipConfirm) {
    if (!context.mounted) return false;
    final PnrStatusConfirmResult? result =
        await showDialog<PnrStatusConfirmResult>(
      context: context,
      builder: (BuildContext ctx) => PnrStatusConfirmDialog(advice: advice),
    );
    if (result == null || !result.send) return false;
    if (result.remember) {
      try {
        await state.store.setSetting('pnr_send_remember', '1');
        await state.store
            .setSetting('pnr_send_remember_state', advice.rememberKey);
      } catch (_) {}
    }
  }
  if (!context.mounted) return false;
  final String? error =
      await state.sendPnrStatusQuery(reminderId: reminderId, pnr: pnr);
  if (!context.mounted) return false;
  final ScaffoldMessengerState? messenger = ScaffoldMessenger.maybeOf(context);
  if (error != null) {
    messenger?.showSnackBar(SnackBar(content: Text(error)));
    return false;
  }
  messenger?.showSnackBar(
    SnackBar(
      content: Text('PNR status requested for $pnr — the reply updates this trip'),
    ),
  );
  return true;
}
