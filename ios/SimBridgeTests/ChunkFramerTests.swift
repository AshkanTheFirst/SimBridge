import XCTest
@testable import SimBridge

final class ChunkFramerTests: XCTestCase {
    func testRoundTripMultiChunkPayload() {
        let payload = Data((0..<1024).map { UInt8(($0 * 7) & 0xFF) })
        let frames = ChunkFramer.chunk(msgId: 42, payload: payload, maxPayloadPerFrame: 20)
        XCTAssertGreaterThan(frames.count, 1)

        let reassembler = ChunkReassembler()
        for frame in frames.dropLast() {
            XCTAssertNil(reassembler.feed(frame))
        }
        let out = reassembler.feed(frames.last!)
        XCTAssertEqual(out, payload)
    }

    func testSingleChunkUsesStartAndEndFlags() {
        let payload = Data("hello".utf8)
        let frames = ChunkFramer.chunk(msgId: 0x1234, payload: payload, maxPayloadPerFrame: 16)
        XCTAssertEqual(frames.count, 1)
        XCTAssertEqual(frames[0][0], 0x03)
        XCTAssertEqual(frames[0][1], 0x12)
        XCTAssertEqual(frames[0][2], 0x34)
        XCTAssertEqual(frames[0][3], 0x00)

        let reassembler = ChunkReassembler()
        XCTAssertEqual(reassembler.feed(frames[0]), payload)
    }

    func testOutOfOrderFrameResetsReassembler() {
        let payload = Data((0..<200).map { UInt8($0 & 0xFF) })
        let frames = ChunkFramer.chunk(msgId: 7, payload: payload, maxPayloadPerFrame: 16)
        XCTAssertGreaterThan(frames.count, 3)

        let reassembler = ChunkReassembler()
        XCTAssertNil(reassembler.feed(frames[0]))
        // Skip frame[1] and feed frame[2]
        XCTAssertNil(reassembler.feed(frames[2]))
        // Next non-start frame should also fail because reassembler reset
        XCTAssertNil(reassembler.feed(frames[3]))
    }

    func testSequenceWrapAroundAbove255Chunks() {
        let payload = Data((0..<5000).map { UInt8($0 & 0xFF) })
        let frames = ChunkFramer.chunk(msgId: 99, payload: payload, maxPayloadPerFrame: 16)
        XCTAssertGreaterThan(frames.count, 260)

        let reassembler = ChunkReassembler()
        var assembled: Data?
        for frame in frames {
            if let done = reassembler.feed(frame) {
                assembled = done
            }
        }
        XCTAssertEqual(assembled, payload)
    }
}
