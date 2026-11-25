package com.simbridge.app.ble

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import kotlin.math.max

/**
 * Chunks and reassembles protocol envelopes across BLE GATT notifications/writes.
 * Frame header (4 bytes): [flags:1][msgId:2 BE][seq:1]
 */
object ChunkFramer {
    const val FLAG_START: Byte = 0x01
    const val FLAG_END: Byte = 0x02
    const val HEADER_SIZE = 4

    fun chunk(msgId: Int, payload: ByteArray, maxPayloadPerFrame: Int): List<ByteArray> {
        val chunkMax = max(16, maxPayloadPerFrame)
        val totalChunks = max(1, (payload.size + chunkMax - 1) / chunkMax)
        val out = ArrayList<ByteArray>(totalChunks)

        for (i in 0 until totalChunks) {
            val start = i * chunkMax
            val end = minOf(payload.size, start + chunkMax)
            val sliceLen = end - start

            var flags = 0
            if (i == 0) flags = flags or FLAG_START.toInt()
            if (i == totalChunks - 1) flags = flags or FLAG_END.toInt()

            val frame = ByteBuffer.allocate(HEADER_SIZE + sliceLen)
                .put(flags.toByte())
                .putShort((msgId and 0xFFFF).toShort())
                .put((i and 0xFF).toByte())
                .put(payload, start, sliceLen)
                .array()
            out.add(frame)
        }
        return out
    }
}

class ChunkReassembler {
    private var activeMsgId: Int? = null
    private var expectedSeq: Int = 0
    private var buffer = ByteArrayOutputStream()

    @Synchronized
    fun reset() {
        activeMsgId = null
        expectedSeq = 0
        buffer.reset()
    }

    @Synchronized
    fun feed(frame: ByteArray): ByteArray? {
        if (frame.size < ChunkFramer.HEADER_SIZE) return null
        val flags = frame[0].toInt() and 0xFF
        val msgId = ((frame[1].toInt() and 0xFF) shl 8) or (frame[2].toInt() and 0xFF)
        val seq = frame[3].toInt() and 0xFF

        val isStart = (flags and ChunkFramer.FLAG_START.toInt()) != 0
        val isEnd = (flags and ChunkFramer.FLAG_END.toInt()) != 0

        if (isStart) {
            activeMsgId = msgId
            expectedSeq = 0
            buffer.reset()
        }

        if (activeMsgId != msgId || seq != expectedSeq) {
            reset()
            return null
        }

        buffer.write(frame, ChunkFramer.HEADER_SIZE, frame.size - ChunkFramer.HEADER_SIZE)
        expectedSeq = (expectedSeq + 1) and 0xFF

        return if (isEnd) {
            val result = buffer.toByteArray()
            reset()
            result
        } else {
            null
        }
    }
}
