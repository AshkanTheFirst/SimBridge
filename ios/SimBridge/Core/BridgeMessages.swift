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

public enum IncomingBridgeMessage: Equatable {
    case status(BridgeStatus)
    case smsReceived(SmsMessageItem)
    case smsHistory(items: [SmsMessageItem], done: Bool)
    case contactsSync(items: [ContactItem], done: Bool)
    case callLogSync(items: [CallLogItem], done: Bool)
    case callEvent(CallEvent)
    case smsSentAck(SmsSentAck)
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
        default:
            return .unknown(type: envelope.type)
        }
    }
}

public enum OutgoingBridgeCommand {
    public static func ping() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "ping"])
    }

    public static func syncAll(smsLimit: Int = 80, callLimit: Int = 50) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "type": "sync_all",
            "smsLimit": smsLimit,
            "callLimit": callLimit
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

    public static func rejectCall() throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "reject_call"])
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
