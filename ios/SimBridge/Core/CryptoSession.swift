import CryptoKit
import Foundation
import Security

public enum CryptoSessionError: Error, LocalizedError {
    case invalidPskLength
    case randomGenerationFailed
    case invalidPacketLength
    case unexpectedPacketType
    case invalidHmac
    case invalidServerPublicKey
    case sessionNotReady
    case replayDetected
    case decryptionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidPskLength: return "PSK must be 32 bytes."
        case .randomGenerationFailed: return "Secure random generation failed."
        case .invalidPacketLength: return "Handshake or encrypted packet has invalid length."
        case .unexpectedPacketType: return "Unexpected protocol packet type."
        case .invalidHmac: return "PSK authentication HMAC check failed."
        case .invalidServerPublicKey: return "Invalid P-256 server public key."
        case .sessionNotReady: return "Encrypted session is not established."
        case .replayDetected: return "Replay or out-of-order counter detected."
        case .decryptionFailed: return "AES-GCM decryption or authentication failed."
        }
    }
}

/// Client-side authenticated ephemeral ECDH (P-256) + HKDF-SHA256 + AES-256-GCM session
/// compatible with Android's `CryptoSession.kt`.
public final class CryptoSession {
    public static let typeClientHello: UInt8 = 0x01
    public static let typeServerHello: UInt8 = 0x02
    public static let typeEncryptedData: UInt8 = 0x10

    private static let dirC2S: UInt8 = 0x01
    private static let dirS2C: UInt8 = 0x02

    private let lock = NSLock()
    private let psk: Data
    private var ephemeralPrivateKey: P256.KeyAgreement.PrivateKey?
    private var clientNonce: Data?
    private var c2sKey: SymmetricKey?
    private var s2cKey: SymmetricKey?
    private var txCounter: UInt64 = 0
    private var lastRxCounter: UInt64 = 0

    public var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return c2sKey != nil && s2cKey != nil
    }

    public init(psk: Data) throws {
        guard psk.count == 32 else {
            throw CryptoSessionError.invalidPskLength
        }
        self.psk = Data(psk)
    }

    /// Builds CLIENT_HELLO: [0x01][clientPub:65][clientNonce:16][hmac:32] (114 bytes)
    public func createClientHello() throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        let priv = P256.KeyAgreement.PrivateKey()
        let pubBytes = priv.publicKey.x963Representation // 65 bytes: 0x04 || X || Y
        let nonce = try Self.randomBytes(count: 16)

        var macInput = Data("SB-HELLO-C".utf8)
        macInput.append(pubBytes)
        macInput.append(nonce)

        let pskKey = SymmetricKey(data: psk)
        let mac = Data(HMAC<SHA256>.authenticationCode(for: macInput, using: pskKey))

        self.ephemeralPrivateKey = priv
        self.clientNonce = nonce
        self.c2sKey = nil
        self.s2cKey = nil
        self.txCounter = 0
        self.lastRxCounter = 0

        var packet = Data(capacity: 114)
        packet.append(Self.typeClientHello)
        packet.append(pubBytes)
        packet.append(nonce)
        packet.append(mac)
        return packet
    }

    /// Verifies SERVER_HELLO and derives directional AES-256-GCM session keys.
    public func processServerHello(_ rawPacket: Data) throws {
        lock.lock()
        defer { lock.unlock() }

        let packet = Data(rawPacket)
        guard packet.count == 114 else { throw CryptoSessionError.invalidPacketLength }
        guard packet[0] == Self.typeServerHello else { throw CryptoSessionError.unexpectedPacketType }
        guard let priv = ephemeralPrivateKey, let clientNonce else {
            throw CryptoSessionError.sessionNotReady
        }

        let serverPubBytes = packet[1..<66]
        let serverNonce = packet[66..<82]
        let serverHmac = packet[82..<114]

        var macInput = Data("SB-HELLO-S".utf8)
        macInput.append(serverPubBytes)
        macInput.append(serverNonce)
        macInput.append(clientNonce)

        let pskKey = SymmetricKey(data: psk)
        guard HMAC<SHA256>.isValidAuthenticationCode(serverHmac, authenticating: macInput, using: pskKey) else {
            throw CryptoSessionError.invalidHmac
        }

        let serverPubKey: P256.KeyAgreement.PublicKey
        do {
            serverPubKey = try P256.KeyAgreement.PublicKey(x963Representation: serverPubBytes)
        } catch {
            throw CryptoSessionError.invalidServerPublicKey
        }

        let sharedSecret = try priv.sharedSecretFromKeyAgreement(with: serverPubKey)
        let ecdhShared = sharedSecret.withUnsafeBytes { Data($0) }

        var ikmData = Data(capacity: ecdhShared.count + psk.count)
        ikmData.append(ecdhShared)
        ikmData.append(psk)
        let ikm = SymmetricKey(data: ikmData)

        var salt = Data(capacity: clientNonce.count + serverNonce.count)
        salt.append(clientNonce)
        salt.append(serverNonce)

        self.c2sKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("SB-C2S-V1".utf8),
            outputByteCount: 32
        )
        self.s2cKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("SB-S2C-V1".utf8),
            outputByteCount: 32
        )
        self.txCounter = 0
        self.lastRxCounter = 0
        self.ephemeralPrivateKey = nil
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard let key = c2sKey else { throw CryptoSessionError.sessionNotReady }
        txCounter &+= 1
        let counter = txCounter

        let nonceData = Self.buildNonce(dir: Self.dirC2S, counter: counter)
        let aad = Self.buildAad(counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)

        var out = Data(capacity: 9 + sealed.ciphertext.count + sealed.tag.count)
        out.append(Self.typeEncryptedData)
        out.append(contentsOf: Self.bigEndianBytes(counter))
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public func decrypt(_ rawPacket: Data) throws -> Data {
        lock.lock()
        defer { lock.unlock() }

        guard let key = s2cKey else { throw CryptoSessionError.sessionNotReady }
        let packet = Data(rawPacket)
        guard packet.count >= 9 + 16 else { throw CryptoSessionError.invalidPacketLength }
        guard packet[0] == Self.typeEncryptedData else { throw CryptoSessionError.unexpectedPacketType }

        let counter = Self.readBigEndianUInt64(packet[1..<9])
        guard counter > lastRxCounter else { throw CryptoSessionError.replayDetected }

        let tagStart = packet.count - 16
        let ciphertext = packet[9..<tagStart]
        let tag = packet[tagStart..<packet.count]

        let nonceData = Self.buildNonce(dir: Self.dirS2C, counter: counter)
        let aad = Self.buildAad(counter: counter)

        do {
            let nonce = try AES.GCM.Nonce(data: nonceData)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let plain = try AES.GCM.open(box, using: key, authenticating: aad)
            lastRxCounter = counter
            return plain
        } catch {
            throw CryptoSessionError.decryptionFailed
        }
    }

    private static func buildNonce(dir: UInt8, counter: UInt64) -> Data {
        var data = Data(capacity: 12)
        data.append(dir)
        data.append(0x00)
        data.append(0x00)
        data.append(0x00)
        data.append(contentsOf: bigEndianBytes(counter))
        return data
    }

    private static func buildAad(counter: UInt64) -> Data {
        var data = Data(capacity: 9)
        data.append(typeEncryptedData)
        data.append(contentsOf: bigEndianBytes(counter))
        return data
    }

    private static func bigEndianBytes(_ value: UInt64) -> [UInt8] {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Array($0) }
    }

    private static func readBigEndianUInt64(_ slice: Data.SubSequence) -> UInt64 {
        var result: UInt64 = 0
        for byte in slice {
            result = (result << 8) | UInt64(byte)
        }
        return result
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw CryptoSessionError.randomGenerationFailed
        }
        return bytes
    }
}
