import XCTest
@testable import SimBridge
#if canImport(SimBridgeShared)
import SimBridgeShared
#endif

final class PairingAndProtocolTests: XCTestCase {
    func testParseValidPairingUri() throws {
        let rawPsk = Data((0..<32).map { UInt8($0) })
        let b64Url = rawPsk.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let uri = "simbridge://pair?v=1&id=ab12cd34&name=HUAWEI%20ELE-L29&psk=\(b64Url)"
        let identity = try PairingURIParser.parse(uri)

        XCTAssertEqual(identity.deviceId, "ab12cd34")
        XCTAssertEqual(identity.deviceName, "HUAWEI ELE-L29")
        XCTAssertEqual(identity.psk, rawPsk)
    }

    func testRejectInvalidPskLength() {
        let shortB64 = Data([1, 2, 3]).base64EncodedString()
        let uri = "simbridge://pair?v=1&id=ab12cd34&name=Test&psk=\(shortB64)"
        XCTAssertThrowsError(try PairingURIParser.parse(uri))
    }

    func testDecodeAllAndroidMessages() throws {
        let statusJson = #"""
        {"type":"status","deviceName":"HUAWEI ELE-L29","battery":91,"charging":true,"sims":[{"slot":0,"carrier":"MCI","number":"+989121112233"}]}
        """#.data(using: .utf8)!
        if case .status(let status) = try IncomingBridgeMessage.decode(from: statusJson) {
            XCTAssertEqual(status.deviceName, "HUAWEI ELE-L29")
            XCTAssertEqual(status.battery, 91)
            XCTAssertTrue(status.charging)
            XCTAssertEqual(status.sims.first?.carrier, "MCI")
        } else {
            XCTFail("Expected .status")
        }

        let callJson = #"""
        {"type":"call_event","state":"ringing","number":"09123456789","name":null,"simSlot":0,"timestamp":1700000000000}
        """#.data(using: .utf8)!
        if case .callEvent(let ev) = try IncomingBridgeMessage.decode(from: callJson) {
            XCTAssertEqual(ev.state, "ringing")
            XCTAssertEqual(ev.number, "09123456789")
            XCTAssertNil(ev.name)
        } else {
            XCTFail("Expected .callEvent")
        }

        let smsAckJson = #"""
        {"type":"sms_sent_ack","reqId":"req-1","ok":true,"error":null}
        """#.data(using: .utf8)!
        if case .smsSentAck(let ack) = try IncomingBridgeMessage.decode(from: smsAckJson) {
            XCTAssertEqual(ack.reqId, "req-1")
            XCTAssertTrue(ack.ok)
            XCTAssertNil(ack.error)
        } else {
            XCTFail("Expected .smsSentAck")
        }
    }

    func testOtpExtractionPersianAndEnglish() {
        XCTAssertEqual(OTPExtractor.extract(from: "بانک ملت: رمز پویا ۴۸۲۹۱۵ جهت خرید اینترنتی"), "482915")
        XCTAssertEqual(OTPExtractor.extract(from: "Your verification code is 739201"), "739201")
        XCTAssertNil(OTPExtractor.extract(from: "سلام ساعت ۵ میام پیشت"))
    }

    func testImaAdpcmRoundTripExactCount() {
        let samples: [Int16] = (0..<320).map { i in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(i) / 16000.0) * 10000.0)
        }
        let encoded = ImaAdpcm.encode(samples)
        XCTAssertLessThan(encoded.count, samples.count * 2)
        let decoded = ImaAdpcm.decode(encoded)
        XCTAssertEqual(decoded.count, samples.count)

        var sqSum = 0.0
        for i in samples.indices {
            let err = abs(Int(samples[i]) - Int(decoded[i]))
            sqSum += Double(err * err)
            if i >= 16 {
                XCTAssertLessThan(err, 1500)
            }
        }
        let rms = sqrt(sqSum / Double(samples.count))
        XCTAssertLessThan(rms, 2000.0)
    }

    func testPersistentCacheRoundTrip() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("SimBridgeTest-\(UUID().uuidString)")
        let store = BridgeCacheStore(directory: tempDir)
        let sms = SmsMessageItem(
            id: "m1",
            address: "09120000000",
            body: "کد تایید: 123456",
            timestamp: 1700000000000,
            isOutgoing: false,
            simSlot: 0,
            contactName: "Test"
        )
        let snapshot = CachedBridgeSnapshot(
            messages: [sms],
            contacts: [ContactItem(id: "c1", name: "Test", phones: ["09120000000"])],
            callLogs: [],
            unreadMessageIds: ["m1"]
        )
        store.save(snapshot)
        let loaded = store.load()
        XCTAssertEqual(loaded.messages, [sms])
        XCTAssertEqual(loaded.unreadMessageIds, ["m1"])
        store.clear()
        try? FileManager.default.removeItem(at: tempDir)
    }
}
