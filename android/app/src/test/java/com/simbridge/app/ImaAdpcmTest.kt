package com.simbridge.app

import com.simbridge.app.audio.ImaAdpcm
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import kotlin.math.sqrt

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

        var sqSum = 0.0
        for (i in input.indices) {
            val err = abs(input[i] - decoded[i])
            sqSum += err.toDouble() * err.toDouble()
            if (i >= 16) {
                assertTrue("Steady-state drift too large at $i: ${input[i]} vs ${decoded[i]}", err < 1500)
            }
        }
        val rms = sqrt(sqSum / input.size)
        assertTrue("RMS error too high: $rms", rms < 2000.0)
    }
}
