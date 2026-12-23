package app.fondation.android.ui.attachments

import app.fondation.android.support.TestUploads
import app.fondation.android.support.tempFile
import java.io.ByteArrayInputStream
import java.io.File
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertIs
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import uniffi.fondation_client_core.TurnAttachment

@OptIn(ExperimentalCoroutinesApi::class)
class DraftFilesTest {
    @Test fun aFileGoesAtOnceAndKeepsItsChip() = runTest {
        val gate = CompletableDeferred<TurnAttachment?>()
        lateinit var progress: (Float) -> Unit
        val files = DraftFiles({ _, p -> progress = p; gate.await() }, backgroundScope)
        files.take { ReadFiles(listOf(tempFile("a.pdf", "application/pdf"))) }
        runCurrent()
        val key = files.state.value.files.single().key
        progress(0.6f); progress(0.4f)
        assertEquals(FilePhase.Uploading(0.6f), files.state.value.files.single().phase)
        assertTrue(files.state.value.ready.isEmpty())
        gate.complete(TurnAttachment("h", "a.pdf", "application/pdf", 3uL))
        runCurrent()
        assertTrue(assertIs<FilePhase.Ready>(files.state.value.files.single().phase).fresh)
        advanceTimeBy(1_400)
        assertFalse(assertIs<FilePhase.Ready>(files.state.value.files.single().phase).fresh)
        assertEquals(key, files.state.value.files.single().key)
        progress(0.9f)
        assertEquals("h", files.state.value.ready.single().hashBlake3)
    }

    @Test fun aFailedFileStaysAndGoesAgain() = runTest {
        var works = false
        val files = DraftFiles({ f, _ -> if (works) TurnAttachment("h", f.name, f.mime, 3uL) else null }, backgroundScope)
        files.take { ReadFiles(listOf(tempFile("a.pdf", "application/pdf"))) }
        runCurrent()
        val item = files.state.value.files.single()
        assertEquals(FilePhase.Failed, item.phase)
        works = true
        files.retry(item.key)
        runCurrent()
        assertEquals(1, files.state.value.ready.size)
    }

    @Test fun aChipRemovedDuringItsUploadDoesNotComeBack() = runTest {
        val gate = CompletableDeferred<TurnAttachment?>()
        val files = DraftFiles({ _, _ -> gate.await() }, backgroundScope)
        files.take { ReadFiles(listOf(tempFile("a.pdf", "application/pdf"))) }
        runCurrent()
        files.remove(files.state.value.files.single().key)
        gate.complete(TurnAttachment("h", "a.pdf", "application/pdf", 3uL))
        runCurrent()
        assertTrue(files.state.value.files.isEmpty())
    }

    @Test fun theLimitsSayWhatWasLeftOut() = runTest {
        val files = DraftFiles(TestUploads, backgroundScope)
        files.restore((1..99).map { TurnAttachment("h$it", "f$it.txt", "text/plain", 1uL) })
        files.take(pastes = 1) { ReadFiles(listOf(tempFile("a.txt", "text/plain"), tempFile("b.txt", "text/plain"), tempFile("c.bmp", "image/bmp")), listOf("Could not read 'd'.")) }
        assertEquals(0, files.state.value.preparing)
        runCurrent()
        assertEquals(100, files.state.value.files.size)
        assertEquals(0, files.state.value.room)
        assertEquals("Could not read 'd'.\nUnsupported image type for 'c.bmp'.\nThe attachment limit has been reached.", files.state.value.notice)
        advanceTimeBy(6_100)
        assertNull(files.state.value.notice)
    }

    @Test fun aSentMessageLeavesTheFilesStillOnTheirWay() = runTest {
        val files = DraftFiles({ f, _ -> if (f.name == "slow.txt") CompletableDeferred<TurnAttachment?>().await() else TurnAttachment(f.name, f.name, f.mime, 3uL) }, backgroundScope)
        files.take { ReadFiles(listOf(tempFile("a.txt", "text/plain"), tempFile("slow.txt", "text/plain"))) }
        runCurrent()
        files.sent(files.state.value.ready)
        assertEquals(listOf("slow.txt"), files.state.value.files.map { it.name })
    }

    @Test fun sharedFilesFollowTheirOwnRules() = runTest {
        val files = DraftFiles(TestUploads, backgroundScope)
        files.restore((1..98).map { TurnAttachment("h$it", "f$it.txt", "text/plain", 1uL) })
        files.takeShared(serverTakesFiles = true) { ReadFiles(listOf("a.txt", "b.txt", "c.txt", "d.txt").map { tempFile(it, "text/plain") } + tempFile("empty.txt", "text/plain", 0)) }
        runCurrent()
        assertEquals(100, files.state.value.files.size)
        assertEquals("'empty.txt' is empty or could not be read.\n2 shared files were skipped because this draft reached the attachment limit.", files.state.value.notice)
        val old = DraftFiles(TestUploads, backgroundScope)
        old.takeShared(serverTakesFiles = false) { ReadFiles(listOf(tempFile("a.txt", "text/plain"), tempFile("b.png", "image/png"))) }
        runCurrent()
        assertEquals(listOf("b.png"), old.state.value.files.map { it.name })
    }

    @Test fun aStreamStopsAtItsLimit() {
        val target = File.createTempFile("cap", null)
        assertTrue(copyUpTo(ByteArrayInputStream(ByteArray(300_000)), target, 100_000) > 100_000)
        assertTrue(target.length() <= 100_000)
        assertEquals(50, copyUpTo(ByteArrayInputStream(ByteArray(50)), target, 100_000))
        target.delete()
    }

    @Test fun wordsAndReferences() {
        assertEquals(41, percent(0.419f))
        assertNull(assetRef("""{"hash_blake3":""}"""))
        assertEquals(12uL, assetRef("""{"hash_blake3":"h","filename":"a","mime":"b","size_bytes":12}""")?.sizeBytes)
        assertEquals(0f, zoomed(androidx.compose.ui.geometry.Offset(40f, 0f), 2f, 1f, androidx.compose.ui.geometry.Offset(10f, 10f), androidx.compose.ui.geometry.Offset(50f, 50f)).getDistance())
    }
}
