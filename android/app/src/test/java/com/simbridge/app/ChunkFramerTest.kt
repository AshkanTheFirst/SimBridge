package com.simbridge.app

import com.simbridge.app.ble.ChunkFramer
import com.simbridge.app.ble.ChunkReassembler
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ChunkFramerTest {
    @Test
    fun roundTripMultiChunkPayload() {
        val payload = ByteArray(1024) { (it * 7).toByte() }
        val frames = ChunkFramer.chunk(msgId = 42, payload = payload, maxPayloadPerFrame = 20)
        val reassembler = ChunkReassembler()

        var out: ByteArray? = null
        for (i in 0 until frames.lastIndex) {
            assertNull(reassembler.feed(frames[i]))
        }
        out = reassembler.feed(frames.last())
        assertArrayEquals(payload, out)
    }
}
