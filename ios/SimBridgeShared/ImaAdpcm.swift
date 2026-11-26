import Foundation

/// Lightweight 4-bit IMA-ADPCM codec for 16 kHz mono 16-bit PCM voice frames.
/// Frame wire format: [predictor: Int16 LE][index: UInt8][reserved: UInt8 = 0][nibbles...]
public enum ImaAdpcm {
    private static let indexTable: [Int] = [
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    ]

    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
        19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
        50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
        337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
        876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
        2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
        5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]

    public static func encode(_ samples: [Int16]) -> Data {
        guard !samples.isEmpty else { return Data() }
        var predictor = Int(samples[0])
        var index = 0
        let nibbleBytes = (samples.count - 1 + 1) / 2
        var out = Data(capacity: 4 + nibbleBytes)

        let p16 = Int16(clamping: predictor)
        out.append(UInt8(truncatingIfNeeded: p16))
        out.append(UInt8(truncatingIfNeeded: p16 >> 8))
        out.append(UInt8(index))
        let hasOddPadding = ((samples.count - 1) & 1) == 1
        out.append(hasOddPadding ? 1 : 0)

        var lowNibble = true
        var currentByte: UInt8 = 0

        for i in 1..<samples.count {
            let sample = Int(samples[i])
            let step = stepTable[index]
            var diff = sample - predictor
            var code = 0
            if diff < 0 {
                code = 8
                diff = -diff
            }
            var delta = step >> 3
            if diff >= step {
                code |= 4
                diff -= step
                delta += step
            }
            if diff >= (step >> 1) {
                code |= 2
                diff -= (step >> 1)
                delta += (step >> 1)
            }
            if diff >= (step >> 2) {
                code |= 1
                delta += (step >> 2)
            }

            if (code & 8) != 0 {
                predictor -= delta
            } else {
                predictor += delta
            }
            predictor = max(-32768, min(32767, predictor))

            index += indexTable[code]
            index = max(0, min(88, index))

            if lowNibble {
                currentByte = UInt8(code & 0x0F)
                lowNibble = false
            } else {
                currentByte |= UInt8((code & 0x0F) << 4)
                out.append(currentByte)
                lowNibble = true
            }
        }
        if !lowNibble {
            out.append(currentByte)
        }
        return out
    }

    public static func decode(_ data: Data) -> [Int16] {
        guard data.count >= 4 else { return [] }
        let lo = Int16(data[0])
        let hi = Int16(Int8(bitPattern: data[1]))
        var predictor = Int((hi << 8) | (lo & 0xFF))
        var index = max(0, min(88, Int(data[2])))
        let hasOddPadding = data[3] == 1

        var samples: [Int16] = [Int16(clamping: predictor)]
        samples.reserveCapacity(1 + (data.count - 4) * 2)

        for byteIdx in 4..<data.count {
            let b = Int(data[byteIdx])
            for shift in [0, 4] {
                if hasOddPadding && byteIdx == data.count - 1 && shift == 4 { break }
                let code = (b >> shift) & 0x0F
                let step = stepTable[index]
                var delta = step >> 3
                if (code & 4) != 0 { delta += step }
                if (code & 2) != 0 { delta += step >> 1 }
                if (code & 1) != 0 { delta += step >> 2 }

                if (code & 8) != 0 {
                    predictor -= delta
                } else {
                    predictor += delta
                }
                predictor = max(-32768, min(32767, predictor))
                samples.append(Int16(clamping: predictor))

                index += indexTable[code]
                index = max(0, min(88, index))
            }
        }
        return samples
    }
}
