package com.hongmeng.fanqie

import android.app.Activity
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Looper
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.Mockito.mock
import org.mockito.Mockito.mockStatic
import org.mockito.Mockito.`when` as whenever

class DocumentPickerBridgeTest {
    @Test
    fun extractSingleUriReadsDataThenClipDataThenExtraStream() {
        val dataUri = mock(Uri::class.java)
        val clipUri = mock(Uri::class.java)
        val streamUri = mock(Uri::class.java)

        val withData = mock(Intent::class.java)
        whenever(withData.data).thenReturn(dataUri)
        assertEquals(dataUri, DocumentPickerBridge.extractSingleUri(withData))

        val clipItem = mock(ClipData.Item::class.java)
        whenever(clipItem.uri).thenReturn(clipUri)
        val clip = mock(ClipData::class.java)
        whenever(clip.itemCount).thenReturn(1)
        whenever(clip.getItemAt(0)).thenReturn(clipItem)
        val withClip = mock(Intent::class.java)
        whenever(withClip.data).thenReturn(null)
        whenever(withClip.clipData).thenReturn(clip)
        assertEquals(clipUri, DocumentPickerBridge.extractSingleUri(withClip))

        val withStream = mock(Intent::class.java)
        whenever(withStream.data).thenReturn(null)
        whenever(withStream.clipData).thenReturn(null)
        @Suppress("DEPRECATION")
        whenever(withStream.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)).thenReturn(streamUri)
        assertEquals(streamUri, DocumentPickerBridge.extractSingleUri(withStream))

        assertNull(DocumentPickerBridge.extractSingleUri(null))
    }

    @Test
    fun extractMultipleUrisDeduplicatesClipDataAndFallsBackToData() {
        val first = mock(Uri::class.java)
        val second = mock(Uri::class.java)
        val item0 = mock(ClipData.Item::class.java).also { whenever(it.uri).thenReturn(first) }
        val item1 = mock(ClipData.Item::class.java).also { whenever(it.uri).thenReturn(second) }
        val item2 = mock(ClipData.Item::class.java).also { whenever(it.uri).thenReturn(first) }
        val clip = mock(ClipData::class.java)
        whenever(clip.itemCount).thenReturn(3)
        whenever(clip.getItemAt(0)).thenReturn(item0)
        whenever(clip.getItemAt(1)).thenReturn(item1)
        whenever(clip.getItemAt(2)).thenReturn(item2)

        val withClip = mock(Intent::class.java)
        whenever(withClip.clipData).thenReturn(clip)
        assertEquals(listOf(first, second), DocumentPickerBridge.extractMultipleUris(withClip))

        val withData = mock(Intent::class.java)
        whenever(withData.clipData).thenReturn(null)
        whenever(withData.data).thenReturn(second)
        assertEquals(listOf(second), DocumentPickerBridge.extractMultipleUris(withData))
    }

    @Test
    fun outcomeReleaseIsIdempotent() {
        var released = 0
        val outcome = DocumentPickerBridge.Outcome(
            resultCode = Activity.RESULT_OK,
            data = null,
            releaseAction = { released++ },
        )
        outcome.release()
        outcome.release()
        assertEquals(1, released)
    }

    @Test
    fun completeReleasesImmediatelyWhenTokenWasCanceled() {
        mockStatic(Looper::class.java).use { loopers ->
            val mainLooper = mock(Looper::class.java)
            loopers.`when`<Looper>(Looper::getMainLooper).thenReturn(mainLooper)
            loopers.`when`<Looper>(Looper::myLooper).thenReturn(mainLooper)
            var released = false
            DocumentPickerBridge.complete(
                token = 999999,
                resultCode = Activity.RESULT_CANCELED,
                data = null,
            ) {
                released = true
            }
            assertTrue(released)
        }
    }
}
