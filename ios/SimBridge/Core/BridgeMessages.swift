import Foundation

public struct SimSlotInfo: Codable, Equatable, Identifiable {
    public let slot: Int
    public let carrier: String
    public let number: String

    public var id: Int { slot }

    public var displayTitle: String {
        let base = carrier.isEmpty ? "SIM \(slot + 1)" : carrier
        return number.isEmpty ? base : "\(base) (\(number))"
    }
}

public struct BridgeStatus: Codable, Equatable {
    public let deviceName: String
    public let battery: Int
    public let charging: Bool
    public let sims: [SimSlotInfo]
}

public struct SmsMessageItem: Codable, Equatable, Identifiable {
    public let id: String
    public let address: String
    public let body: String
    public let timestamp: Int64
    public let isOutgoing: Bool
    public let simSlot: Int
    public let contactName: String?

    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000.0)
    }

    public var displayName: String {
        if let contactName, !contactName.isEmpty {
            return contactName
        }
        return address
    }

    public var extractedOtp: String? {
        guard !isOutgoing else { return nil }
        return OTPExtractor.extract(from: body)
    }
}

public enum OTPExtractor {
    private static let keywords = [
        "رمز", "کد", "تایید", "تأیید", "پویا", "یکبار", "یک‌بار", "بانک", "ورود",
        "code", "otp", "pin", "verification", "verify", "passcode", "auth"
    ]

    public static func extract(from text: String) -> String? {
        let normalized = normalizeDigits(text)
        let lower = normalized.lowercased()
        guard keywords.contains(where: { lower.contains($0) }) else {
            return nil
        }
        let pattern = #"(?<!\d)(\d{4,8})(?!\d)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        guard let match = regex.firstMatch(in: normalized, range: range),
              let swiftRange = Range(match.range(at: 1), in: normalized) else {
            return nil
        }
        return String(normalized[swiftRange])
    }

    public static func normalizeDigits(_ input: String) -> String {
        var out = String()
        out.reserveCapacity(input.count)
        for ch in input {
            switch ch {
            case "۰", "٠": out.append("0")
            case "۱", "١": out.append("1")
            case "۲", "٢": out.append("2")
            case "۳", "٣": out.append("3")
            case "۴", "٤": out.append("4")
            case "۵", "٥": out.append("5")
            case "۶", "٦": out.append("6")
            case "۷", "٧": out.append("7")
            case "۸", "٨": out.append("8")
            case "۹", "٩": out.append("9")
            default: out.append(ch)
            }
        }
        return out
    }
}

public struct ContactItem: Codable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let phones: [String]
}

public struct CallLogItem: Codable, Equatable, Identifiable {
    public let id: String
    public let number: String
    public let name: String?
    public let callType: String
    public let timestamp: Int64
    public let duration: Int64
    public let simSlot: Int

    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp) / 1000.0)
    }

    public var displayName: String {
        if let name, !name.isEmpty { return name }
        return number.isEmpty ? "ناشناس" : number
    }
}

public struct CallEvent: Codable, Equatable {
    public let state: String // "ringing" | "offhook" | "idle" | "missed"
    public let number: String
    public let name: String?
    public let simSlot: Int
    public let timestamp: Int64
}

public struct SmsSentAck: Codable, Equatable {
    public let reqId: String
    public let ok: Bool
    public let error: String?
}

public struct CallCommandAck: Codable, Equatable {
    public let ok: Bool
    public let error: String?
}

public struct AudioReadyInfo: Codable, Equatable {
    public let host: String
    public let port: Int
    public let sampleRate: Int
    public let codec: String
    public let sessionToken: String
}

public struct AudioCapabilitiesInfo: Codable, Equatable {
    public let daemonRunning: Bool
    public let twoWaySupported: Bool
    public let listenOnlySupported: Bool
    public let detail: String
}

public enum IncomingBridgeMessage: Equatable {
    case status(BridgeStatus)
    case smsReceived(SmsMessageItem)
    case smsHistory(items: [SmsMessageItem], done: Bool)
    case contactsSync(items: [ContactItem], done: Bool)
    case callLogSync(items: [CallLogItem], done: Bool)
    case callEvent(CallEvent)
    case smsSentAck(SmsSentAck)
    case callAck(CallCommandAck)
    case audioReady(AudioReadyInfo)
    case audioStopped
    case audioCapabilities(AudioCapabilitiesInfo)
    case unknown(type: String)

    private struct EnvelopeType: Decodable {
        let type: String
    }

    private struct SmsHistoryEnvelope: Decodable {
        let items: [SmsMessageItem]
        let done: Bool
    }

    private struct ContactsEnvelope: Decodable {
        let items: [ContactItem]
        let done: Bool
    }

    private struct CallLogEnvelope: Decodable {
        let items: [CallLogItem]
        let done: Bool
    }

    public static func decode(from data: Data) throws -> IncomingBridgeMessage {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(EnvelopeType.self, from: data)
        switch envelope.type {
        case "status":
            return .status(try decoder.decode(BridgeStatus.self, from: data))
        case "sms_received":
            return .smsReceived(try decoder.decode(SmsMessageItem.self, from: data))
        case "sms_history":
            let payload = try decoder.decode(SmsHistoryEnvelope.self, from: data)
            return .smsHistory(items: payload.items, done: payload.done)
        case "contacts_sync":
            let payload = try decoder.decode(ContactsEnvelope.self, from: data)
            return .contactsSync(items: payload.items, done: payload.done)
        case "call_log_sync":
            let payload = try decoder.decode(CallLogEnvelope.self, from: data)
            return .callLogSync(items: payload.items, done: payload.done)
        case "call_event":
            return .callEvent(try decoder.decode(CallEvent.self, from: data))
        case "sms_sent_ack":
            return .smsSentAck(try decoder.decode(SmsSentAck.self, from: data))
        case "call_ack":
            return .callAck(try decoder.decode(CallCommandAck.self, from: data))
        case "audio_ready":
            return .audioReady(try decoder.decode(AudioReadyInfo.self, from: data))
        case "audio_stopped":
            return .audioStopped
        case "audio_capabilities":
            return .audioCapabilities(try decoder.decode(AudioCapabilitiesInfo.self, from: data))
        default:
            return .unknown(type: envelope.type)
        }
    }
}

public enum OutgoingBridgeCommand {
    public static func ping() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "ping"])
    }

    public static func syncAll(smsLimit: Int = 80, callLimit: Int = 50, includeContacts: Bool = true) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "sync_all",
            "smsLimit": smsLimit,
            "callLimit": callLimit,
            "includeContacts": includeContacts
        ])
    }

    public static func sendSms(reqId: String, address: String, body: String, simSlot: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "send_sms",
            "reqId": reqId,
            "address": address,
            "body": body,
            "simSlot": simSlot
        ])
    }

    public static func makeCall(number: String, simSlot: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "make_call",
            "number": number,
            "simSlot": simSlot
        ])
    }

    public static func rejectCall() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "reject_call"])
    }

    public static func answerCall() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "answer_call"])
    }

    public static func probeAudio() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "probe_audio"])
    }
}

public enum PhoneNormalizer {
    public static func suffixKey(_ phone: String) -> String {
        let digits = phone.filter(\.isNumber)
        if digits.count > 10 {
            return String(digits.suffix(10))
        }
        return digits.isEmpty ? phone.trimmingCharacters(in: .whitespacesAndNewlines) : digits
    }
}
