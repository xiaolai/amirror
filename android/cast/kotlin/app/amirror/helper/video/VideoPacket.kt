package app.amirror.helper

import java.nio.ByteBuffer

object VideoPacket {
    val MAGIC: ByteArray = byteArrayOf(0x41, 0x4D, 0x56, 0x01) // "AMV\x01"
    const val FLAG_CONFIG: Int = 0x01
    const val FLAG_KEYFRAME: Int = 0x02
    const val HEADER_BYTES: Int = 9 // 4 magic + 1 flags + 2 width + 2 height
    const val MAX_DIMENSION: Int = 4096
    const val MAX_PAYLOAD_BYTES: Int = 8 * 1024 * 1024

    data class Decoded(
        val flags: Int,
        val width: Int,
        val height: Int,
        val annexB: ByteArray,
    ) {
        val isConfig: Boolean get() = (flags and FLAG_CONFIG) != 0
        val isKeyframe: Boolean get() = (flags and FLAG_KEYFRAME) != 0
    }

    fun roundToEven(value: Int, minSize: Int = 64, maxSize: Int = 1280): Int {
        val clamped = value.coerceIn(minSize, maxSize)
        return (clamped and 1.inv()).coerceAtLeast(minSize)
    }

    fun encode(flags: Int, width: Int, height: Int, annexB: ByteArray): ByteArray? {
        if (width !in 1..MAX_DIMENSION || height !in 1..MAX_DIMENSION) return null
        if (annexB.isEmpty() || annexB.size > MAX_PAYLOAD_BYTES) return null
        val packet = ByteArray(HEADER_BYTES + annexB.size)
        System.arraycopy(MAGIC, 0, packet, 0, MAGIC.size)
        packet[4] = (flags and 0xFF).toByte()
        packet[5] = ((width ushr 8) and 0xFF).toByte()
        packet[6] = (width and 0xFF).toByte()
        packet[7] = ((height ushr 8) and 0xFF).toByte()
        packet[8] = (height and 0xFF).toByte()
        System.arraycopy(annexB, 0, packet, HEADER_BYTES, annexB.size)
        return packet
    }

    fun encodeFromBuffer(
        flags: Int,
        width: Int,
        height: Int,
        buffer: ByteBuffer,
        offset: Int,
        size: Int,
    ): ByteArray? {
        if (size <= 0 || size > MAX_PAYLOAD_BYTES) return null
        val payload = ByteArray(size)
        val duplicate = buffer.duplicate()
        duplicate.position(offset)
        duplicate.limit(offset + size)
        duplicate.get(payload)
        return encode(flags, width, height, payload)
    }

    fun decode(packet: ByteArray?): Decoded? {
        if (packet == null || packet.size <= HEADER_BYTES || packet.size > HEADER_BYTES + MAX_PAYLOAD_BYTES) {
            return null
        }
        for (i in MAGIC.indices) {
            if (packet[i] != MAGIC[i]) return null
        }
        val flags = packet[4].toInt() and 0xFF
        val width = ((packet[5].toInt() and 0xFF) shl 8) or (packet[6].toInt() and 0xFF)
        val height = ((packet[7].toInt() and 0xFF) shl 8) or (packet[8].toInt() and 0xFF)
        if (width !in 1..MAX_DIMENSION || height !in 1..MAX_DIMENSION) return null
        val payload = packet.copyOfRange(HEADER_BYTES, packet.size)
        return Decoded(flags = flags, width = width, height = height, annexB = payload)
    }
}
