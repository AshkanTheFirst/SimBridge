package com.simbridge.app

import com.simbridge.app.audio.ImaAdpcm
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class ImaAdpcmTest {
    @Test
    fun roundTripPcmApproximation() {
        val input = ShortArray(320) { i -> ((i * 137) % 12000 - 6000).toShort() }
        val encoded = ImaAdpcm.encode(input)
        assertTrue(encoded.size < input.size * 2)
        val decoded = ImaAdpcm.decode(encoded)
        assertEquals(input.size, decoded.size)
        for (i in input.indices) {
            assertTrue("Drift too large at $i", abs(input[i] - decoded[i]) < 1500)
        }
    }
}
