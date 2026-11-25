import Foundation
import Security

public struct PairingIdentity: Codable, Equatable {
    public let deviceId: String
    public let deviceName: String
    public let psk: Data
    public var peripheralUUIDString: String?

    public init(deviceId: String, deviceName: String, psk: Data, peripheralUUIDString: String? = nil) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.psk = psk
        self.peripheralUUIDString = peripheralUUIDString
    }
}

public enum PairingURIError: Error, LocalizedError {
    case invalidSchemeOrHost
    case unsupportedVersion
    case missingDeviceId
    case invalidPsk

    public var errorDescription: String? {
        switch self {
        case .invalidSchemeOrHost: return "Invalid SimBridge pairing QR URI."
        case .unsupportedVersion: return "Unsupported pairing protocol version."
        case .missingDeviceId: return "Missing device ID in pairing URI."
        case .invalidPsk: return "Invalid 32-byte PSK in pairing URI."
        }
    }
}

public enum PairingURIParser {
    /// Parses `simbridge://pair?v=1&id=<8-hex>&name=<url-encoded>&psk=<base64url-no-pad-32-bytes>`
    public static func parse(_ rawString: String) throws -> PairingIdentity {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "simbridge",
              components.host?.lowercased() == "pair" else {
            throw PairingURIError.invalidSchemeOrHost
        }

        let query = Dictionary(
            (components.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )

        guard query["v"] == "1" else {
            throw PairingURIError.unsupportedVersion
        }
        guard let deviceId = query["id"], !deviceId.isEmpty else {
            throw PairingURIError.missingDeviceId
        }
        guard let pskParam = query["psk"], let psk = decodeBase64UrlNoPad(pskParam), psk.count == 32 else {
            throw PairingURIError.invalidPsk
        }

        let rawName = query["name"] ?? "Android Bridge"
        let cleanName = rawName.removingPercentEncoding ?? rawName
        return PairingIdentity(
            deviceId: deviceId,
            deviceName: cleanName.isEmpty ? "Android Bridge" : cleanName,
            psk: psk
        )
    }

    public static func decodeBase64UrlNoPad(_ input: String) -> Data? {
        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = base64.count % 4
        if rem != 0 {
            base64.append(String(repeating: "=", count: 4 - rem))
        }
        return Data(base64Encoded: base64)
    }
}

public final class PairingKeychainStore {
    private let service: String
    private let account = "pairing_identity_v1"

    public init(service: String = "com.simbridge.ios.keychain") {
        self.service = service
    }

    public func load() -> PairingIdentity? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(PairingIdentity.self, from: data)
    }

    @discardableResult
    public func save(_ identity: PairingIdentity) -> Bool {
        guard let data = try? JSONEncoder().encode(identity) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var insertQuery = query
        insertQuery[kSecValueData as String] = data
        insertQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(insertQuery as CFDictionary, nil) == errSecSuccess
    }

    public func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
