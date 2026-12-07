package app.smsgrid.smsgrid

import android.database.Cursor
import android.net.Uri
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Hosts the Flutter UI and exposes exactly one native capability: reading the
 * device SMS inbox.
 *
 * Classification, extraction and storage all live in Dart, so this class stays
 * deliberately thin — a query, a cursor walk, and a list of maps. That keeps the
 * platform-specific surface small enough to audit, which matters for an app
 * whose entire permission request is "read my text messages".
 */
class MainActivity : FlutterActivity() {

    private val channelName = "app.smsgrid/sms"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "readInbox" -> {
                        val limit = call.argument<Int>("limit") ?: 2000
                        val since = call.argument<Long>("since")
                        try {
                            result.success(readInbox(limit, since))
                        } catch (error: SecurityException) {
                            result.error("no_permission", "SMS permission was not granted", null)
                        } catch (error: Exception) {
                            result.error("read_failed", error.message, null)
                        }
                    }
                    "countInbox" -> {
                        try {
                            result.success(countInbox())
                        } catch (error: SecurityException) {
                            result.error("no_permission", "SMS permission was not granted", null)
                        } catch (error: Exception) {
                            result.error("count_failed", error.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun countInbox(): Int {
        contentResolver.query(
            Uri.parse("content://sms/inbox"),
            arrayOf("_id"),
            null, null, null
        ).use { cursor ->
            return cursor?.count ?: 0
        }
    }

    /** Every inbox message, newest first, as plain maps for Dart. */
    private fun readInbox(limit: Int, since: Long?): List<Map<String, Any?>> {
        val projection = arrayOf("_id", "address", "body", "date", "read")
        val selection = if (since != null) "date > ?" else null
        val selectionArgs = if (since != null) arrayOf(since.toString()) else null
        val order = "date DESC LIMIT $limit"

        val out = ArrayList<Map<String, Any?>>()
        val cursor: Cursor? = contentResolver.query(
            Uri.parse("content://sms/inbox"),
            projection, selection, selectionArgs, order
        )
        cursor?.use {
            val idIndex = it.getColumnIndexOrThrow("_id")
            val addressIndex = it.getColumnIndexOrThrow("address")
            val bodyIndex = it.getColumnIndexOrThrow("body")
            val dateIndex = it.getColumnIndexOrThrow("date")
            val readIndex = it.getColumnIndexOrThrow("read")

            while (it.moveToNext()) {
                val address = it.getString(addressIndex) ?: ""
                val body = it.getString(bodyIndex) ?: ""
                if (body.isEmpty()) continue
                out.add(
                    mapOf(
                        "id" to it.getLong(idIndex).toString(),
                        "address" to address,
                        "body" to body,
                        "date" to it.getLong(dateIndex),
                        "read" to (it.getInt(readIndex) == 1)
                    )
                )
            }
        }
        return out
    }
}
