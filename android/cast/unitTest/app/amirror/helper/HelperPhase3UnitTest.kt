package app.amirror.helper

import app.amirror.helper.ui.HelperSessionMode
import app.amirror.helper.ui.HelperUiState
import app.amirror.helper.ui.VideoTransportMode
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

class HelperPhase3UnitTest {

    @Test
    fun videoPacketRoundTripPreservesFlagsDimensionsAndPayload() {
        val annexB = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xE0.toByte(), 0x1E)
        val wire = VideoPacket.encode(
            flags = VideoPacket.FLAG_CONFIG or VideoPacket.FLAG_KEYFRAME,
            width = 720,
            height = 1280,
            annexB = annexB,
        )
        assertNotNull(wire)
        assertEquals(VideoPacket.HEADER_BYTES + annexB.size, wire!!.size)

        val decoded = VideoPacket.decode(wire)
        assertNotNull(decoded)
        assertTrue(decoded!!.isConfig)
        assertTrue(decoded.isKeyframe)
        assertEquals(720, decoded.width)
        assertEquals(1280, decoded.height)
        assertArrayEquals(annexB, decoded.annexB)
    }

    @Test
    fun videoPacketRejectsInvalidDimensionsAndBadMagic() {
        val sample = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65)
        assertNull(VideoPacket.encode(0, 0, 1280, sample))
        assertNull(VideoPacket.encode(0, 5000, 1280, sample))
        assertNull(VideoPacket.encode(0, 720, 1280, ByteArray(0)))

        val valid = VideoPacket.encode(VideoPacket.FLAG_KEYFRAME, 640, 480, sample)!!
        val corrupted = valid.copyOf().apply { this[0] = 0x00 }
        assertNull(VideoPacket.decode(corrupted))
    }

    @Test
    fun videoPacketEncodeFromBufferSlicesSubrangeCleanly() {
        val backing = ByteBuffer.wrap(byteArrayOf(9, 9, 0, 0, 0, 1, 0x65, 0x11, 7, 7))
        val wire = VideoPacket.encodeFromBuffer(
            flags = VideoPacket.FLAG_KEYFRAME,
            width = 1080,
            height = 2400,
            buffer = backing,
            offset = 2,
            size = 6,
        )
        val decoded = VideoPacket.decode(wire)
        assertNotNull(decoded)
        assertArrayEquals(byteArrayOf(0, 0, 0, 1, 0x65, 0x11), decoded!!.annexB)
    }

    @Test
    fun roundToEvenClampsAndAlignsForHardwareH264() {
        assertEquals(64, VideoPacket.roundToEven(13))
        assertEquals(720, VideoPacket.roundToEven(721))
        assertEquals(1280, VideoPacket.roundToEven(2400))
    }

    @Test
    fun statusPacketIncludesVideoCodecWhenProvided() {
        val packet = StatusPacket(true, "", "dev-1", "Pixel 10a", 42L, false, "h264")
        val json = StatusPacket.payloadJson(packet.encode())
        assertNotNull(json)
        assertTrue(json!!.contains("\"videoCodec\":\"h264\""))
        assertTrue(json.contains("\"controlsActive\":true"))
    }

    @Test
    fun fullScreenPixelMaskAcceptsVisibleTapsInsideDisplayBounds() {
        val geometry = FrameGeometryState.Geometry(1080, 2400, 420, 0)
        val mask = FrameGeometryState.PixelMask.fullScreen()
        assertTrue(mask.visibleAt(geometry, 540, 1200))
        assertTrue(mask.hasWindowPixels(geometry, 0, 100, 1080, 2300))
        assertFalse(mask.visibleAt(geometry, -1, 100))
        assertFalse(mask.visibleAt(geometry, 1080, 100))
    }

    @Test
    fun helperUiStateReflectsHonestSessionModesAndPairingCountdown() {
        val idle = HelperUiState(isRunning = false, controlsServiceEnabled = false)
        assertEquals(HelperSessionMode.IDLE, idle.sessionMode)

        val fullControl = HelperUiState(
            isRunning = true,
            statusResId = 1,
            controlsServiceEnabled = true,
            controlsOptIn = true,
        )
        assertEquals(HelperSessionMode.FULL_CONTROL, fullControl.sessionMode)

        val viewOnly = HelperUiState(
            isRunning = true,
            statusResId = 1,
            controlsServiceEnabled = false,
            controlsOptIn = true,
        )
        assertEquals(HelperSessionMode.VIEW_ONLY, viewOnly.sessionMode)

        assertEquals(120, HelperUiState.remainingPairingSeconds(1_000L, 1_000L))
        assertEquals(60, HelperUiState.remainingPairingSeconds(1_000L, 61_000L))
        assertEquals(0, HelperUiState.remainingPairingSeconds(1_000L, 125_000L))
        assertEquals(VideoTransportMode.H264_HARDWARE, VideoTransportMode.fromWireName("h264"))
        assertEquals(VideoTransportMode.ADAPTIVE_JPEG, VideoTransportMode.fromWireName("jpeg"))
    }

    @Test
    fun spinaContractConstantsMatchHelperLimits() {
        assertEquals(1, HelperUiState.EXPECTED_KERNEL_ABI_VERSION)
        assertEquals(1L, HelperUiState.MEDIA_ABI_VERSION)
        assertEquals(ClipboardPacket.MAX_TEXT_BYTES.toLong(), HelperUiState.MAX_CLIPBOARD_BYTES)
        assertEquals("Balanced", HelperUiState.DEFAULT_VIDEO_QUALITY)
    }
}
