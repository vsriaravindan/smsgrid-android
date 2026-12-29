# Robustness audit — SMSGrid vs Fossify Messages (1.23.0)

Reference: **Fossify Messages** (`github.com/FossifyOrg/Messages`, GPL-3.0, ~1.7k
stars, active), the maintained successor of Simple SMS Messenger. Files read:
`helpers/NotificationHelper.kt`, `receivers/*` (`SmsReceiver`,
`MarkAsReadReceiver`, `DirectReplyReceiver`, `RescheduleAlarmsReceiver`,
`SmsStatusSentReceiver`, …), `databases/MessagesDatabase.kt` (Room, v11),
`AndroidManifest.xml`, `extensions/Context.kt` (notification helpers).

This is what was checked, what matched, what was missing and was fixed here, and
what is deliberately different.

## Notifications

| Area | Fossify Messages | SMSGrid before 1.23.0 | In 1.23.0 |
| --- | --- | --- | --- |
| Per-conversation MessagingStyle card | Yes (active-notification history) | Yes (SharedPreferences history, 24h TTL) | Same, plus history cleared on cancel/dismiss/read so old messages never leak into a new card |
| Tap opens that exact SMS / thread | ThreadActivity | `openNotification` → message detail (cold + live) | Unchanged |
| **Mark as read action** | `MarkAsReadReceiver` updates SQLite + cancels card | **Missing** | `MessageActionReceiver.ACTION_MARK_READ`: marks sender's unread rows read, cancels card, tells the running app (`dataChanged`) |
| Swipe-away cleanup | Card disappears | History lingered up to 24h | `deleteIntent` → `ACTION_DISMISSED` clears that sender's history |
| Card cancelled when read in app | Yes | **No** — the shade kept claiming unread | `cancelConversation` channel call from inbox row open, sender thread open, notification open, message hide |
| Notification id namespaces | thread hash; random for failures | Reminder ids, OTP ids, conversation hashes could collide and overwrite each other | Disjoint namespaces: reminders `0x1…`, OTP `0x2…`, conversations `0x3…` |
| "Copy code" OTP action | n/a | Yes | Unchanged (now carries the namespaced id) |
| Sending-failed / delete-from-shade / inline reply | Yes | Not present | Deliberately not added: inline reply contradicts the standing rule that sending exists only from the compose screen; send failures are shown in the foreground compose screen |
| Channel setup | High-importance channel with sound/lights/vibration | `New messages` HIGH, `Reminders` DEFAULT, `One-time codes` HIGH | Unchanged |
| Permission gate | POST_NOTIFICATIONS checked | `canPost` checks permission + app switch | Unchanged |

## Receivers, alarms and scheduling

| Area | Fossify Messages | SMSGrid before | In 1.23.0 |
| --- | --- | --- | --- |
| Boot / package-replaced re-arm | `BOOT_COMPLETED`, `MY_PACKAGE_REPLACED`, `TIME_SET`, `TIMEZONE_CHANGED` | Boot, package-replaced, quickboot | Adds `TIME_SET` + `TIMEZONE_CHANGED` |
| Exact alarm fallback | Platform default | `canScheduleExactAlarms` check → inexact fallback | Unchanged |
| Reminder Done / Snooze from shade | (not a reminder app) | Updated SQLite; UI kept stale until next reload | Also cancels namespaced card and broadcasts `DATA_CHANGED`; running app reloads |
| Stored alarm copy | n/a | **Dropped `sender` (and never stored `code`)**, so a restored OTP alert lost its message target | All fields round-trip |
| Recurring spawn / delivered parcel settles | n/a | Did not bump `dataVersion`, so kept-alive tabs stayed stale | Sync bumps `dataVersion` for removed rows, settled parcels and spawned recurrences |
| Multi-part SMS joined | Yes | Yes | Unchanged |
| MMS | Full MMS | Deliberately not implemented; explicit one-time notice | Unchanged (documented limitation) |

## Database (DBMS)

| Area | Fossify Messages (Room) | SMSGrid before | In 1.23.0 |
| --- | --- | --- | --- |
| Engine / mode | Room, SQLite, WAL default | sqflite, `PRAGMA journal_mode=WAL` on open | Same |
| **Concurrent writers** | Room serialises one process; background service shares DB | Foreground engine, background-ingest engine and native receivers all open the file with **busy timeout 0** → any overlap threw `SQLITE_BUSY` | `PRAGMA busy_timeout = 5000` on every connection; receivers set 3000 on their raw handles |
| Schema migrations | Room migrations 1→11, `fallbackToDestructiveMigration` (data loss on gaps) | 16 numbered, tested, non-destructive migrations | v17 adds an index (data untouched) |
| Inbox query plan | DAO queries over indexed columns | First inbox page used `idx_messages_live_rank` + **TEMP B-TREE sort** of every live row | `idx_messages_live_order (deleted, blocked, received_at DESC, id DESC)` serves WHERE + ORDER BY; `EXPLAIN QUERY PLAN` has no temp sort |
| Duplicate detection | Room queries | `external_id` unique + `idx_messages_content (sender, received_at)`; verified MULTI-INDEX OR plan | Same (already indexed) |
| Large batch ingest | Room transactions | One transaction per page → long DB lock on 3,000+ first import (fixed in 1.22.1: 100-record chunks) | Same |
| Last-view cache | none (Room re-queries) | none — cold start re-queried Money/Tracker | `ui_cache_v1:` snapshots in `settings` (1.22.3), invalidated on restore/erase/demo/re-sort |
| Backup / restore | JSON backup files | Encrypted `.sgrid` payload, replace-all restore, migration-safe import | Same; restore clears snapshots and stale notification cards |

## Deliberately different (not missing)

- **No MMS fetch/display.** Documented in-app before becoming default and in
  Settings; the WAP push receiver says so once.
- **No inline reply from notifications** (standing rule: sending only from the
  compose screen, with a recipient and body the person supplied).
- **No scheduled SMS, no delivery reports** — out of scope for an organiser that
  never sends automatically.
- **Sender names in notification cards** show the address, not a contact lookup:
  the background engine has no contacts read and permissions stay minimal.

## Tests pinned in 1.23.0

- `NotificationRobustnessTest` (6 Robolectric tests): Mark-as-read action and
  delete intent on message cards; disjoint namespaces (reminder + OTP + message
  with the same numeric id all live at once); `MessageActionReceiver` marks only
  the sender's unread rows, cancels only that card and broadcasts
  `DATA_CHANGED`; cancelled conversation history starts fresh; alarm
  sender/code round-trip; reminder Done cancels the namespaced card and
  broadcasts.
- `db_robustness_test.dart`: `busy_timeout = 5000`; inbox plan uses
  `idx_messages_live_order` with no TEMP B-TREE; v16 → v17 upgrade creates the
  index and keeps rows.
- `native_sync_test.dart`: `dataChanged` bridge hop, `dataVersion` bump with
  listener notification, `cancelConversation` channel call.
