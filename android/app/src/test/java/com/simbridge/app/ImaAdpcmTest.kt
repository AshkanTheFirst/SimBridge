package com.simbridge.app

import com.simbridge.app.audio.ImaAdpcm
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin

class ImaAdpcmTest {
    @Test
    fun roundTripPcmApproximation() {
        val input = ShortArray(320) { i ->
            (sin(2.0 * PI * 440.0 * i / 16000.0) * 10000.0).toInt().toShort()
        }
        val encoded = ImaAdpcm.encode(input)
        assertTrue(encoded.size < input.size * 2)
        val decoded = ImaAdpcm.decode(encoded)
        assertEquals(input.size, decoded.size)
        for (i in input.indices) {
            assertTrue("Drift too large at $i: ${input[i]} vs ${decoded[i]}", abs(input[i] - decoded[i]) < 1500)
        }
    }
}
