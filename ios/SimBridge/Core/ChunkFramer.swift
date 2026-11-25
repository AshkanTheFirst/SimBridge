import Foundation

/// Chunks and reassembles protocol envelopes across BLE GATT writes and notifications.
/// Frame header (4 bytes): [flags:1][msgId:2 BE][seq:1]
public enum ChunkFramer {
    public static let flagStart: UInt8 = 0x01
    public static let flagEnd: UInt8 = 0x02
    public static let headerSize = 4

    public static func chunk(msgId: UInt16, payload: Data, maxPayloadPerFrame: Int) -> [Data] {
        let chunkMax = max(16, maxPayloadPerFrame)
        let totalChunks = max(1, (payload.count + chunkMax - 1) / chunkMax)
        var frames: [Data] = []
        frames.reserveCapacity(totalChunks)

        for i in 0..<totalChunks {
            let start = i * chunkMax
            let end = min(payload.count, start + chunkMax)
            let slice = payload[start..<end]

            var flags: UInt8 = 0
            if i == 0 { flags |= flagStart }
            if i == totalChunks - 1 { flags |= flagEnd }

            var frame = Data(capacity: headerSize + slice.count)
            frame.append(flags)
            frame.append(UInt8((msgId >> 8) & 0xFF))
            frame.append(UInt8(msgId & 0xFF))
            frame.append(UInt8(i & 0xFF))
            frame.append(slice)
            frames.append(frame)
        }
        return frames
    }
}

public final class ChunkReassembler {
    private let lock = NSLock()
    private var activeMsgId: UInt16?
    private var expectedSeq: UInt8 = 0
    private var buffer = Data()

    public init() {}

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetUnlocked()
    }

    public func feed(_ rawFrame: Data) -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let frame = Data(rawFrame)
        guard frame.count >= ChunkFramer.headerSize else { return nil }

        let flags = frame[0]
        let msgId = (UInt16(frame[1]) << 8) | UInt16(frame[2])
        let seq = frame[3]

        let isStart = (flags & ChunkFramer.flagStart) != 0
        let isEnd = (flags & ChunkFramer.flagEnd) != 0

        if isStart {
            activeMsgId = msgId
            expectedSeq = 0
            buffer.removeAll(keepingCapacity: true)
        }

        guard activeMsgId == msgId, seq == expectedSeq else {
            resetUnlocked()
            return nil
        }

        buffer.append(frame[ChunkFramer.headerSize..<frame.count])
        expectedSeq = expectedSeq &+ 1

        if isEnd {
            let result = buffer
            resetUnlocked()
            return result
        }
        return nil
    }

    private func resetUnlocked() {
        activeMsgId = nil
        expectedSeq = 0
        buffer.removeAll(keepingCapacity: false)
    }
}
