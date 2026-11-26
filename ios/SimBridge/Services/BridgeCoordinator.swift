import Foundation
import SwiftUI
import UIKit
import UserNotifications

public struct SmsThread: Identifiable, Equatable {
    public let id: String
    public let address: String
    public let displayName: String
    public let messages: [SmsMessageItem]

    public var latestMessage: SmsMessageItem? {
        messages.last
    }
}

public struct ActiveCallBanner: Equatable {
    public let number: String
    public let name: String?
    public let state: String
}

@MainActor
public final class BridgeCoordinator: ObservableObject {
    public static weak var shared: BridgeCoordinator?

    @Published public private(set) var identity: PairingIdentity?
    @Published public private(set) var connectionState: BleConnectionState = .idle
    @Published public private(set) var bridgeStatus: BridgeStatus?
    @Published public private(set) var messages: [SmsMessageItem] = []
    @Published public private(set) var contacts: [ContactItem] = []
    @Published public private(set) var callLogs: [CallLogItem] = []
    @Published public private(set) var activeCallBanner: ActiveCallBanner?
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var isSyncing: Bool = false
    @Published public private(set) var lastSmsAck: SmsSentAck?
    @Published public var pairingError: String?
    @Published public private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @AppStorage("autoCopyOtp") public var autoCopyOtp: Bool = true

    private let keychain: PairingKeychainStore
    private let bleManager: BleCentralManager
    private let callKitManager: CallKitManager

    private var pendingSmsDrafts: [String: SmsMessageItem] = [:]
    private var incomingSmsBuffer: [SmsMessageItem] = []
    private var incomingContactsBuffer: [ContactItem] = []
    private var incomingCallLogBuffer: [CallLogItem] = []

    public init(
        keychain: PairingKeychainStore = PairingKeychainStore(),
        bleManager: BleCentralManager = BleCentralManager(),
        callKitManager: CallKitManager = CallKitManager()
    ) {
        self.keychain = keychain
        self.bleManager = bleManager
        self.callKitManager = callKitManager
        self.identity = keychain.load()
        Self.shared = self

        wireCallbacks()
        refreshNotificationStatus()
        NotificationService.shared.requestAuthorization { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNotificationStatus()
            }
        }

        if let identity {
            bleManager.configure(identity: identity, autoConnect: true)
        }
    }

    public var latestOtpMessage: SmsMessageItem? {
        let cutoff = Int64((Date().timeIntervalSince1970 - 600) * 1000)
        return messages
            .filter { $0.timestamp >= cutoff && $0.extractedOtp != nil }
            .sorted { $0.timestamp > $1.timestamp }
            .first
    }

    public var groupedThreads: [SmsThread] {
        let grouped = Dictionary(grouping: messages) { msg in
            PhoneNormalizer.suffixKey(msg.address)
        }
        return grouped.map { key, items in
            let sorted = items.sorted { $0.timestamp < $1.timestamp }
            let latest = sorted.last
            let contactMatch = resolveContactName(for: latest?.address ?? key)
            let name = latest?.contactName ?? contactMatch ?? latest?.address ?? key
            return SmsThread(
                id: key,
                address: latest?.address ?? key,
                displayName: name.isEmpty ? (latest?.address ?? key) : name,
                messages: sorted
            )
        }
        .sorted { ($0.latestMessage?.timestamp ?? 0) > ($1.latestMessage?.timestamp ?? 0) }
    }

    public var chunkPayloadBytes: Int {
        bleManager.negotiatedChunkPayloadSize
    }

    // MARK: - Pairing & Lifecycle

    public func handleIncomingURL(_ url: URL) {
        pair(using: url.absoluteString)
    }

    public func pair(using rawUri: String) {
        do {
            let parsed = try PairingURIParser.parse(rawUri)
            keychain.save(parsed)
            identity = parsed
            pairingError = nil
            appendLog("Paired with \(parsed.deviceName) (ID: \(parsed.deviceId))")
            bleManager.configure(identity: parsed, autoConnect: true)
        } catch {
            pairingError = error.localizedDescription
            appendLog("Pairing failed: \(error.localizedDescription)")
        }
    }

    public func unpair() {
        bleManager.disconnect()
        keychain.clear()
        identity = nil
        bridgeStatus = nil
        messages = []
        contacts = []
        callLogs = []
        activeCallBanner = nil
        appendLog("Device unpaired and Keychain cleared.")
    }

    public func reconnect() {
        bleManager.reconnect()
    }

    public func disconnect() {
        bleManager.disconnect()
    }

    // MARK: - Commands

    public func sendPing() {
        guard let data = try? OutgoingBridgeCommand.ping() else { return }
        bleManager.sendEncryptedJson(data)
    }

    public func syncAll(smsLimit: Int = 80, callLimit: Int = 50) {
        guard connectionState.isEncrypted else { return }
        isSyncing = true
        incomingSmsBuffer.removeAll()
        incomingContactsBuffer.removeAll()
        incomingCallLogBuffer.removeAll()
        guard let data = try? OutgoingBridgeCommand.syncAll(smsLimit: smsLimit, callLimit: callLimit) else {
            isSyncing = false
            return
        }
        bleManager.sendEncryptedJson(data)
        appendLog("Requested full sync from Android...")
    }

    public func sendSms(to address: String, body: String, simSlot: Int) {
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty, !trimmedBody.isEmpty else { return }

        let reqId = UUID().uuidString
        let draft = SmsMessageItem(
            id: reqId,
            address: trimmedAddress,
            body: trimmedBody,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            isOutgoing: true,
            simSlot: simSlot,
            contactName: resolveContactName(for: trimmedAddress)
        )
        pendingSmsDrafts[reqId] = draft
        messages.append(draft)

        if let data = try? OutgoingBridgeCommand.sendSms(
            reqId: reqId,
            address: trimmedAddress,
            body: trimmedBody,
            simSlot: simSlot
        ) {
            bleManager.sendEncryptedJson(data)
            appendLog("Sending SMS to \(trimmedAddress) via SIM \(simSlot + 1)...")
        }
    }

    public func rejectIncomingCall() {
        if let data = try? OutgoingBridgeCommand.rejectCall() {
            bleManager.sendEncryptedJson(data)
            appendLog("Sent reject_call command to Android.")
        }
        callKitManager.endActiveCallLocally()
        activeCallBanner = nil
    }

    public func triggerTestCallKit() {
        callKitManager.simulateIncomingCall()
        appendLog("Triggered local CallKit incoming call test.")
    }

    public func refreshNotificationStatus() {
        NotificationService.shared.checkAuthorizationStatus { [weak self] status in
            self?.notificationStatus = status
        }
    }

    public func requestNotifications() {
        NotificationService.shared.requestAuthorization { [weak self] _ in
            self?.refreshNotificationStatus()
        }
    }

    // MARK: - Private Wiring

    private func wireCallbacks() {
        bleManager.onStateChanged = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectionState = state
                if state == .encrypted {
                    self.syncAll()
                }
            }
        }

        bleManager.onPeripheralDiscoveredUUID = { [weak self] uuid in
            Task { @MainActor [weak self] in
                guard let self, var current = self.identity else { return }
                if current.peripheralUUIDString != uuid.uuidString {
                    current.peripheralUUIDString = uuid.uuidString
                    self.identity = current
                    self.keychain.save(current)
                }
            }
        }

        bleManager.onMessageReceived = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.handleIncomingMessage(message)
            }
        }

        bleManager.onLog = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendLog(line)
            }
        }

        callKitManager.onRejectRequested = { [weak self] in
            Task { @MainActor [weak self] in
                self?.rejectIncomingCall()
            }
        }

        callKitManager.onCallAnswered = { [weak self] number in
            Task { @MainActor [weak self] in
                self?.appendLog("CallKit answered call from \(number). Use Android phone or BT HFP for audio.")
            }
        }

        callKitManager.onCallEnded = { [weak self] in
            Task { @MainActor [weak self] in
                self?.activeCallBanner = nil
            }
        }

        callKitManager.onCallKitError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(msg)
            }
        }

        callKitManager.onIncomingCallFallback = { number, displayName in
            NotificationService.shared.postIncomingCallNotification(number: number, name: displayName)
        }

        NotificationService.shared.onQuickReply = { [weak self] address, body, simSlot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.connectionState.isEncrypted else {
                    self.appendLog("Quick reply failed: Android not connected.")
                    return
                }
                self.sendSms(to: address, body: body, simSlot: simSlot)
            }
        }

        NotificationService.shared.onRejectCall = { [weak self] in
            Task { @MainActor [weak self] in
                self?.rejectIncomingCall()
            }
        }

        NotificationService.shared.onOtpCopied = { [weak self] otp in
            Task { @MainActor [weak self] in
                self?.appendLog("OTP copied from notification: \(otp)")
            }
        }
    }

    private func handleIncomingMessage(_ message: IncomingBridgeMessage) {
        switch message {
        case .status(let status):
            bridgeStatus = status

        case .smsReceived(let sms):
            if !messages.contains(where: { $0.id == sms.id }) {
                messages.append(sms)
            }
            if autoCopyOtp, let otp = sms.extractedOtp {
                UIPasteboard.general.string = otp
                appendLog("Auto-copied OTP: \(otp)")
            }
            NotificationService.shared.postIncomingSmsNotification(sms)
            appendLog("New SMS from \(sms.displayName)")

        case .smsHistory(let items, let done):
            incomingSmsBuffer.append(contentsOf: items)
            if done {
                mergeSyncedMessages(incomingSmsBuffer)
                incomingSmsBuffer.removeAll()
                appendLog("Synced \(messages.count) SMS messages.")
            }

        case .contactsSync(let items, let done):
            incomingContactsBuffer.append(contentsOf: items)
            if done {
                contacts = incomingContactsBuffer
                incomingContactsBuffer.removeAll()
                appendLog("Synced \(contacts.count) contacts.")
            }

        case .callLogSync(let items, let done):
            incomingCallLogBuffer.append(contentsOf: items)
            if done {
                callLogs = incomingCallLogBuffer
                incomingCallLogBuffer.removeAll()
                isSyncing = false
                appendLog("Synced \(callLogs.count) call log entries.")
            }

        case .callEvent(let event):
            callKitManager.handleRemoteCallEvent(event)
            switch event.state {
            case "ringing":
                activeCallBanner = ActiveCallBanner(number: event.number, name: event.name, state: event.state)
                NotificationService.shared.postIncomingCallNotification(number: event.number, name: event.name)
            case "offhook":
                activeCallBanner = ActiveCallBanner(number: event.number, name: event.name, state: event.state)
            case "missed":
                activeCallBanner = nil
                NotificationService.shared.postMissedCallNotification(number: event.number, name: event.name)
            case "idle":
                activeCallBanner = nil
            default:
                break
            }
            appendLog("Call state: \(event.state) (\(event.name ?? event.number))")

        case .smsSentAck(let ack):
            lastSmsAck = ack
            if !ack.ok {
                messages.removeAll { $0.id == ack.reqId }
                appendLog("SMS send failed: \(ack.error ?? "unknown error")")
            } else {
                appendLog("SMS sent successfully.")
            }
            pendingSmsDrafts.removeValue(forKey: ack.reqId)

        case .unknown(let type):
            appendLog("Ignored unknown message type: \(type)")
        }
    }

    private func mergeSyncedMessages(_ synced: [SmsMessageItem]) {
        var byId: [String: SmsMessageItem] = [:]
        for item in messages { byId[item.id] = item }
        for item in synced { byId[item.id] = item }
        messages = byId.values.sorted { $0.timestamp < $1.timestamp }
    }

    private func resolveContactName(for phone: String) -> String? {
        let target = PhoneNormalizer.suffixKey(phone)
        guard target.count >= 7 else { return nil }
        return contacts.first { contact in
            contact.phones.contains { PhoneNormalizer.suffixKey($0) == target }
        }?.name
    }

    private func appendLog(_ text: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let stamp = formatter.string(from: Date())
        logs.insert("[\(stamp)] \(text)", at: 0)
        if logs.count > 80 {
            logs.removeLast(logs.count - 80)
        }
    }
}
