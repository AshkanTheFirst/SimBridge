package com.simbridge.app.audio

import java.io.ByteArrayOutputStream

/**
 * 4-bit IMA-ADPCM codec for 16 kHz mono 16-bit PCM voice frames.
 * Wire format matches iOS `ImaAdpcm.swift` byte-for-byte:
 * [predictor: Int16 LE][index: UInt8][reserved: UInt8 = 0][nibbles...]
 */
object ImaAdpcm {
    private val indexTable = intArrayOf(
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    )

    private val stepTable = intArrayOf(
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    )

    fun encode(samples: ShortArray, length: Int = samples.size): ByteArray {
        if (length <= 0) return ByteArray(0)
        var predictor = samples[0].toInt()
        var index = 0
        val out = ByteArrayOutputStream(4 + (length / 2))

        out.write(predictor and 0xFF)
        out.write((predictor shr 8) and 0xFF)
        out.write(index and 0xFF)
        val hasOddPadding = ((length - 1) and 1) == 1
        out.write(if (hasOddPadding) 1 else 0)

        var lowNibble = true
        var currentByte = 0

        for (i in 1 until length) {
            val sample = samples[i].toInt()
            val step = stepTable[index]
            var diff = sample - predictor
            var code = 0
            if (diff < 0) {
                code = 8
                diff = -diff
            }
            var delta = step shr 3
            if (diff >= step) {
                code = code or 4
                diff -= step
                delta += step
            }
            if (diff >= (step shr 1)) {
                code = code or 2
                diff -= (step shr 1)
                delta += (step shr 1)
            }
            if (diff >= (step shr 2)) {
                code = code or 1
                delta += (step shr 2)
            }

            predictor = if ((code and 8) != 0) predictor - delta else predictor + delta
            predictor = predictor.coerceIn(-32768, 32767)

            index = (index + indexTable[code]).coerceIn(0, 88)

            if (lowNibble) {
                currentByte = code and 0x0F
                lowNibble = false
            } else {
                currentByte = currentByte or ((code and 0x0F) shl 4)
                out.write(currentByte)
                lowNibble = true
            }
        }
        if (!lowNibble) {
            out.write(currentByte)
        }
        return out.toByteArray()
    }

    fun decode(data: ByteArray): ShortArray {
        if (data.size < 4) return ShortArray(0)
        val lo = data[0].toInt() and 0xFF
        val hi = data[1].toInt() // signed high byte
        var predictor = (hi shl 8) or lo
        var index = (data[2].toInt() and 0xFF).coerceIn(0, 88)
        val hasOddPadding = (data[3].toInt() and 0xFF) == 1

        val out = ArrayList<Short>(1 + (data.size - 4) * 2)
        out.add(predictor.coerceIn(-32768, 32767).toShort())

        for (i in 4 until data.size) {
            val b = data[i].toInt() and 0xFF
            for (shift in intArrayOf(0, 4)) {
                if (hasOddPadding && i == data.size - 1 && shift == 4) break
                val code = (b ushr shift) and 0x0F
                val step = stepTable[index]
                var delta = step shr 3
                if ((code and 4) != 0) delta += step
                if ((code and 2) != 0) delta += (step shr 1)
                if ((code and 1) != 0) delta += (step shr 2)

                predictor = if ((code and 8) != 0) predictor - delta else predictor + delta
                predictor = predictor.coerceIn(-32768, 32767)
                out.add(predictor.toShort())

                index = (index + indexTable[code]).coerceIn(0, 88)
            }
        }
        return out.toShortArray()
    }
}
