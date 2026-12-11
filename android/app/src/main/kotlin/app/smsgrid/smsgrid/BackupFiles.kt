package app.smsgrid.smsgrid

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns

/**
 * The two rules of a backup file that are worth testing without a device.
 *
 * The picker itself cannot be exercised here — there is no phone and no emulator —
 * so everything in this object is deliberately a pure function of plain values: the
 * size cap and the naming fallback. What is left in `MainActivity` is the
 * `startActivityForResult` plumbing and the stream copies, which is the part that
 * genuinely needs a real Storage Access Framework provider to mean anything.
 */
object BackupFiles {

    /**
     * Refuse a file bigger than this, and say so.
     *
     * The whole database is decrypted into memory, then parsed, then written into
     * SQLite: a 500 MB pick would OOM on a ₹10,000 phone with a message about a
     * missing class name. 64 MB is roughly a decade of SMS with headroom, and a
     * `.sgrid` file that large is far more likely to be the wrong file than a real
     * backup.
     */
    const val MAX_BYTES: Long = 64L * 1024 * 1024

    /** The MIME type a backup is written as, and the one the picker filters on. */
    const val MIME: String = "application/octet-stream"

    /**
     * Why a file this size cannot be opened, or null when it can.
     *
     * Separate from the read so the message is written once. `null` size means the
     * provider would not say; the read then enforces the cap as it goes, because a
     * size a provider does not report is not a size that is small.
     */
    fun tooLargeReason(sizeBytes: Long?): String? {
        if (sizeBytes == null || sizeBytes <= MAX_BYTES) return null
        return "That file is ${megabytes(sizeBytes)} MB. A backup must be under " +
            "${MAX_BYTES / (1024 * 1024)} MB to open here."
    }

    /**
     * The name to show the owner, from the best of three sources.
     *
     * A document provider's DISPLAY_NAME is what the person sees in their own file
     * manager, so it wins. A provider that answers null leaves the URI's last
     * segment, which at least identifies the document. Only if both are empty does
     * the caller's suggestion stand — and it is never better than either, because it
     * describes the file we hoped to write, not the one that was chosen.
     */
    fun nameFor(displayName: String?, uri: Uri?, fallback: String): String {
        val fromProvider = displayName?.trim().orEmpty()
        if (fromProvider.isNotEmpty()) return fromProvider
        val fromUri = uri?.lastPathSegment?.trim().orEmpty()
        if (fromUri.isNotEmpty()) return fromUri
        return fallback
    }

    private fun megabytes(bytes: Long): String =
        String.format("%.0f", bytes.toDouble() / (1024.0 * 1024.0))
}

/** What a picked document turned out to be, before its bytes are read. */
internal data class PickedDocument(val name: String, val size: Long?)

/**
 * Ask a document provider what it knows about [uri].
 *
 * `size` is `OpenableColumns.SIZE`, which providers are allowed to leave null; the
 * caller treats that as "unknown, so read defensively" rather than "small".
 */
internal fun readDocumentInfo(
    resolver: ContentResolver,
    uri: Uri,
    fallbackName: String,
): PickedDocument {
    var displayName: String? = null
    var size: Long? = null
    try {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)
            ?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val nameIndex = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (nameIndex >= 0 && !cursor.isNull(nameIndex)) {
                        displayName = cursor.getString(nameIndex)
                    }
                    val sizeIndex = cursor.getColumnIndex(OpenableColumns.SIZE)
                    if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) {
                        size = cursor.getLong(sizeIndex)
                    }
                }
            }
    } catch (_: Exception) {
        // A provider that will not answer the query is not a provider that will not
        // hand over the bytes; fall through to the name and the read.
    }
    return PickedDocument(
        name = BackupFiles.nameFor(displayName, uri, fallbackName),
        size = size,
    )
}

/**
 * Every byte of [uri], refusing to grow past [limit].
 *
 * Reading with a cap rather than trusting the reported size is the point: a provider
 * that answers `SIZE = 10 MB` for a 400 MB document would otherwise still take the
 * phone down, and the owner would see the app die rather than a sentence.
 */
internal fun readAllBytes(
    resolver: ContentResolver,
    uri: Uri,
    limit: Long = BackupFiles.MAX_BYTES,
): ByteArray {
    val stream = resolver.openInputStream(uri)
        ?: throw IllegalStateException("That file could not be opened. Nothing here was changed.")
    stream.use { input ->
        val out = java.io.ByteArrayOutputStream()
        val buffer = ByteArray(64 * 1024)
        var total = 0L
        while (true) {
            val read = input.read(buffer)
            if (read <= 0) break
            total += read
            if (total > limit) {
                throw BackupTooLargeException(total)
            }
            out.write(buffer, 0, read)
        }
        return out.toByteArray()
    }
}

/** A document grew past [BackupFiles.MAX_BYTES] while it was being read. */
class BackupTooLargeException(val bytesRead: Long) : Exception("backup_too_large")
