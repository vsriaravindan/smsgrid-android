/// PNR Status action shared by the Tracker trip card and the Inbox journey
/// banner: sends `PNR <number>` to 139 (Indian Railways) after the owner agrees,
/// and shows when the status was last checked.
library;

// ignore_for_file: deprecated_member_use
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/links.dart' show extractPnr;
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
  bool remember = false;
  final String savedChoice =
      await state.store.getSetting('pnr_send_remember') ?? '';
  final bool skipConfirm = savedChoice == '1';
  if (state.isDefaultSmsApp && !skipConfirm) {
    if (!context.mounted) return false;
    final bool? go = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => StatefulBuilder(
        builder: (BuildContext ctx, StateSetter setInner) => AlertDialog(
          title: const Text('SMSGrid wants to send one message to 139.'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(Icons.paid_outlined, size: 22, color: Colors.amber.shade600),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'This may cause charges on your mobile account.',
                      style: TextStyle(fontSize: 13, height: 1.4),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              CheckboxListTile(
                value: remember,
                onChanged: (bool? v) => setInner(() => remember = v ?? false),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
                title: const Text('Remember my choice'),
              ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Send'),
            ),
          ],
        ),
      ),
    );
    if (go != true) return false;
    if (remember) {
      try {
        await state.store.setSetting('pnr_send_remember', '1');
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
