import CryptoKit
import XCTest
@testable import SimBridge

final class CryptoSessionTests: XCTestCase {
    private let psk = Data((0..<32).map { UInt8($0 + 1) })

    func testFullHandshakeAndBidirectionalEncryption() throws {
        let client = try CryptoSession(psk: psk)
        let clientHello = try client.createClientHello()
        XCTAssertEqual(clientHello.count, 114)
        XCTAssertEqual(clientHello[0], CryptoSession.typeClientHello)

        // Simulate Android SERVER_HELLO generation
        let clientPubBytes = clientHello[1..<66]
        let clientNonce = clientHello[66..<82]
        let clientHmac = clientHello[82..<114]

        let expectedClientMacInput = Data("SB-HELLO-C".utf8) + clientPubBytes + clientNonce
        XCTAssertTrue(
            HMAC<SHA256>.isValidAuthenticationCode(
                clientHmac,
                authenticating: expectedClientMacInput,
                using: SymmetricKey(data: psk)
            )
        )

        let serverPriv = P256.KeyAgreement.PrivateKey()
        let serverPubBytes = serverPriv.publicKey.x963Representation
        let serverNonce = Data((100..<116).map { UInt8($0) })
        let serverMacInput = Data("SB-HELLO-S".utf8) + serverPubBytes + serverNonce + clientNonce
        let serverHmac = Data(HMAC<SHA256>.authenticationCode(for: serverMacInput, using: SymmetricKey(data: psk)))

        var serverHello = Data([CryptoSession.typeServerHello])
        serverHello.append(serverPubBytes)
        serverHello.append(serverNonce)
        serverHello.append(serverHmac)

        try client.processServerHello(serverHello)
        XCTAssertTrue(client.isReady)

        // Derive server-side keys
        let clientPubKey = try P256.KeyAgreement.PublicKey(x963Representation: clientPubBytes)
        let shared = try serverPriv.sharedSecretFromKeyAgreement(with: clientPubKey)
        let ecdhShared = shared.withUnsafeBytes { Data($0) }
        let ikm = SymmetricKey(data: ecdhShared + psk)
        let salt = clientNonce + serverNonce
        let c2sKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("SB-C2S-V1".utf8), outputByteCount: 32)
        let s2cKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("SB-S2C-V1".utf8), outputByteCount: 32)

        // C2S: client encrypts -> server decrypts
        let pingPlain = Data(#"{"type":"ping"}"#.utf8)
        let c2sPacket = try client.encrypt(pingPlain)
        XCTAssertEqual(c2sPacket[0], CryptoSession.typeEncryptedData)

        let c2sCounterBytes = c2sPacket[1..<9]
        let c2sNonce = try AES.GCM.Nonce(data: Data([0x01, 0x00, 0x00, 0x00]) + c2sCounterBytes)
        let c2sAad = Data([CryptoSession.typeEncryptedData]) + c2sCounterBytes
        let c2sBox = try AES.GCM.SealedBox(
            nonce: c2sNonce,
            ciphertext: c2sPacket[9..<(c2sPacket.count - 16)],
            tag: c2sPacket[(c2sPacket.count - 16)..<c2sPacket.count]
        )
        let serverDecrypted = try AES.GCM.open(c2sBox, using: c2sKey, authenticating: c2sAad)
        XCTAssertEqual(serverDecrypted, pingPlain)

        // S2C: server encrypts -> client decrypts
        let statusPlain = Data(#"{"type":"status","deviceName":"Huawei P30","battery":84,"charging":false,"sims":[]}"#.utf8)
        let counter1BE = Data([0, 0, 0, 0, 0, 0, 0, 1])
        let s2cNonce = try AES.GCM.Nonce(data: Data([0x02, 0x00, 0x00, 0x00]) + counter1BE)
        let s2cAad = Data([CryptoSession.typeEncryptedData]) + counter1BE
        let sealedS2C = try AES.GCM.seal(statusPlain, using: s2cKey, nonce: s2cNonce, authenticating: s2cAad)
        let s2cPacket = Data([CryptoSession.typeEncryptedData]) + counter1BE + sealedS2C.ciphertext + sealedS2C.tag

        let clientDecrypted = try client.decrypt(s2cPacket)
        XCTAssertEqual(clientDecrypted, statusPlain)

        // Replay must be rejected
        XCTAssertThrowsError(try client.decrypt(s2cPacket)) { error in
            guard case CryptoSessionError.replayDetected = error else {
                return XCTFail("Expected replayDetected, got \(error)")
            }
        }
    }

    func testInvalidServerHmacIsRejected() throws {
        let client = try CryptoSession(psk: psk)
        let _ = try client.createClientHello()
        var bogusServerHello = Data(repeating: 0xAA, count: 114)
        bogusServerHello[0] = CryptoSession.typeServerHello

        XCTAssertThrowsError(try client.processServerHello(bogusServerHello)) { error in
            guard case CryptoSessionError.invalidHmac = error else {
                return XCTFail("Expected invalidHmac, got \(error)")
            }
        }
    }
}
