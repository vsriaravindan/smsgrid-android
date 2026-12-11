package app.smsgrid.smsgrid

import android.net.Uri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * The two parts of the backup file transport that are pure enough to test here.
 *
 * The picker itself needs a real Storage Access Framework provider and a person to
 * tap it, and there is no phone or emulator on this machine — so these tests cover
 * the size cap and the name fallback, which are the two places a wrong answer costs
 * the owner something they can see. Robolectric is used only for `Uri`, which is an
 * Android class.
 */
@RunWith(RobolectricTestRunner::class)
// Robolectric 4.14.1 bundles android-all up to SDK 35; the project targets 36.
@org.robolectric.annotation.Config(sdk = [35])
class BackupFilesTest {

    @Test
    fun a_file_at_the_cap_is_allowed() {
        assertNull(BackupFiles.tooLargeReason(BackupFiles.MAX_BYTES))
    }

    @Test
    fun one_byte_over_the_cap_is_refused_with_the_limit_in_words() {
        val reason = BackupFiles.tooLargeReason(BackupFiles.MAX_BYTES + 1)
        assertTrue("expected a refusal, got $reason", reason != null)
        // The sentence has to say the limit: "too large" alone leaves the owner with
        // no idea what to do about it.
        assertTrue("the message must name the cap: $reason", reason!!.contains("64 MB"))
    }

    @Test
    fun an_unknown_size_is_read_defensively_rather_than_refused() {
        // A provider that will not report SIZE is treated as small and the cap is
        // enforced while reading, because refusing every file from such a provider
        // would make restore impossible on some phones for no reason.
        assertNull(BackupFiles.tooLargeReason(null))
    }

    @Test
    fun the_provider_name_wins_because_it_is_what_the_person_saw() {
        val uri = Uri.parse("content://com.android.externalstorage.documents/document/primary%3ADownload%2Fweird.sgrid")
        assertEquals(
            "smsgrid-backup-20261211.sgrid",
            BackupFiles.nameFor("smsgrid-backup-20261211.sgrid", uri, "fallback.sgrid"),
        )
    }

    @Test
    fun a_blank_provider_name_falls_back_to_the_uri_segment() {
        val uri = Uri.parse("content://docs/document/primary%3ADownload%2Fweird.sgrid")
        assertEquals(
            "primary:Download/weird.sgrid",
            BackupFiles.nameFor("   ", uri, "fallback.sgrid"),
        )
    }

    @Test
    fun nothing_from_the_provider_and_no_uri_still_yields_a_name() {
        assertEquals("fallback.sgrid", BackupFiles.nameFor(null, null, "fallback.sgrid"))
    }

    @Test
    fun a_large_document_reports_megabytes_not_bytes() {
        val reason = BackupFiles.tooLargeReason(400L * 1024 * 1024)
        assertTrue("expected the size in MB: $reason", reason != null && reason.contains("400 MB"))
    }
}
