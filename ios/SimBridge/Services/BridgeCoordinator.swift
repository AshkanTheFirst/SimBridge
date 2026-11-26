import AVFoundation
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
    public let isTest: Bool

    public init(number: String, name: String?, state: String, isTest: Bool = false) {
        self.number = number
        self.name = name
        self.state = state
        self.isTest = isTest
    }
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
    @Published public var lastActionError: String?
    @Published public var pairingError: String?
    @Published public private(set) var notificationStatus: UNAuthorizationStatus = .notDetermined
    @Published public private(set) var unreadMessageIds: Set<String> = []
    @Published public private(set) var audioCapabilities: AudioCapabilitiesInfo?
    @Published public private(set) var isAudioStreaming: Bool = false
    @Published public private(set) var isSpeakerOn: Bool = false
    @Published public private(set) var isLiveActivityActive: Bool = false
    @AppStorage("autoCopyOtp") public var autoCopyOtp: Bool = true

    private let keychain: PairingKeychainStore
    private let cacheStore: BridgeCacheStore
    private let bleManager: BleCentralManager
    private let callKitManager: CallKitManager
    private let liveActivityManager = LiveActivityManager()
    private let audioClient = AudioBridgeClient()
    private var pendingAudioReady: AudioReadyInfo?
    private var isAudioSessionActive = false
    private var usingDirectAudioSession = false
    private var answeredViaCallKit = false
    private var awaitingFullSyncContacts = false

    private var pendingSmsDrafts: [String: SmsMessageItem] = [:]
    private var incomingSmsBuffer: [SmsMessageItem] = []
    private var incomingContactsBuffer: [ContactItem] = []
    private var incomingCallLogBuffer: [CallLogItem] = []

    public init(
        keychain: PairingKeychainStore = PairingKeychainStore(),
        cacheStore: BridgeCacheStore = BridgeCacheStore(),
        bleManager: BleCentralManager = BleCentralManager(),
        callKitManager: CallKitManager = CallKitManager()
    ) {
        self.keychain = keychain
        self.cacheStore = cacheStore
        self.bleManager = bleManager
        self.callKitManager = callKitManager
        self.identity = keychain.load()
        Self.shared = self

        let cached = cacheStore.load()
        self.messages = []
        self.contacts = cached.contacts
        self.callLogs = cached.callLogs
        self.unreadMessageIds = cached.unreadMessageIds
        self.mergeSyncedMessages(cached.messages)
        self.isLiveActivityActive = liveActivityManager.isRunning

        wireCallbacks()
        refreshNotificationStatus()
        applyAppBadgeCount()
        NotificationService.shared.requestAuthorization { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshNotificationStatus()
            }
        }

        if let identity {
            bleManager.configure(identity: identity, autoConnect: true)
        }
    }

    public var unreadCount: Int {
        unreadMessageIds.count
    }

    public func unreadCount(for thread: SmsThread) -> Int {
        thread.messages.filter { unreadMessageIds.contains($0.id) }.count
    }

    public func markThreadRead(_ thread: SmsThread) {
        let ids = Set(thread.messages.map(\.id))
        let before = unreadMessageIds.count
        unreadMessageIds.subtract(ids)
        if unreadMessageIds.count != before {
            persistCache()
            applyAppBadgeCount()
            refreshLiveActivityIfRunning()
        }
    }

    public func markAllRead() {
        guard !unreadMessageIds.isEmpty else { return }
        unreadMessageIds.removeAll()
        persistCache()
        applyAppBadgeCount()
        refreshLiveActivityIfRunning()
    }

    public func toggleLiveActivity() {
        if liveActivityManager.isRunning {
            liveActivityManager.endAll()
            isLiveActivityActive = false
            appendLog("Live Activity / Dynamic Island stopped.")
        } else {
            let deviceName = bridgeStatus?.deviceName ?? identity?.deviceName ?? "Android Phone"
            liveActivityManager.startOrUpdate(
                deviceName: deviceName,
                isConnected: connectionState.isConnected,
                isEncrypted: connectionState.isEncrypted,
                battery: bridgeStatus?.battery ?? -1,
                isCharging: bridgeStatus?.charging ?? false,
                simSummary: buildSimSummary(),
                unreadCount: unreadCount
            )
            isLiveActivityActive = liveActivityManager.isRunning
            appendLog(isLiveActivityActive ? "Live Activity started." : "Live Activity unavailable in Settings.")
        }
    }

    public func probeAndroidAudio() {
        guard connectionState.isEncrypted,
              let data = try? OutgoingBridgeCommand.probeAudio() else { return }
        bleManager.sendEncryptedJson(data)
        appendLog("Probing Android Phase 2 audio daemon...")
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
        deactivateDirectAudioSession()
        NotificationService.shared.clearIncomingCallNotification()
        answeredViaCallKit = false
        liveActivityManager.endAll()
        keychain.clear()
        cacheStore.clear()
        identity = nil
        bridgeStatus = nil
        messages = []
        contacts = []
        callLogs = []
        unreadMessageIds = []
        activeCallBanner = nil
        isLiveActivityActive = false
        applyAppBadgeCount()
        appendLog("Device unpaired, cache and Keychain cleared.")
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

    public func syncAll(smsLimit: Int = 60, callLimit: Int = 40, includeContacts: Bool = true) {
        guard connectionState.isEncrypted else { return }
        isSyncing = true
        awaitingFullSyncContacts = includeContacts
        incomingSmsBuffer.removeAll()
        incomingContactsBuffer.removeAll()
        incomingCallLogBuffer.removeAll()
        guard let data = try? OutgoingBridgeCommand.syncAll(
            smsLimit: smsLimit,
            callLimit: callLimit,
            includeContacts: includeContacts
        ) else {
            isSyncing = false
            awaitingFullSyncContacts = false
            return
        }
        bleManager.sendEncryptedJson(data)
        appendLog(includeContacts ? "Requested full sync from Android..." : "Requested fast SMS & call sync from Android...")
    }

    public func sendSms(to address: String, body: String, simSlot: Int) {
        let cleanAddress = normalizeDialNumber(address)
        let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanAddress.isEmpty, !trimmedBody.isEmpty else {
            lastActionError = "شماره گیرنده یا متن پیامک نامعتبر است."
            return
        }
        guard connectionState.isEncrypted else {
            lastActionError = "اتصال بلوتوث با گوشی اندروید برقرار نیست."
            appendLog("SMS blocked: Android not connected.")
            return
        }

        let resolvedSlot = resolveValidSimSlot(simSlot)
        let reqId = UUID().uuidString
        let draft = SmsMessageItem(
            id: reqId,
            address: cleanAddress,
            body: trimmedBody,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            isOutgoing: true,
            simSlot: resolvedSlot,
            contactName: resolveContactName(for: cleanAddress)
        )
        pendingSmsDrafts[reqId] = draft
        messages.append(draft)

        if let data = try? OutgoingBridgeCommand.sendSms(
            reqId: reqId,
            address: cleanAddress,
            body: trimmedBody,
            simSlot: resolvedSlot
        ) {
            bleManager.sendEncryptedJson(data)
            appendLog("Sending SMS to \(cleanAddress) via SIM \(resolvedSlot + 1)...")
        }
    }

    public func makeCall(to number: String, simSlot: Int? = nil) {
        let cleanNumber = normalizeDialNumber(number)
        guard !cleanNumber.isEmpty else {
            lastActionError = "شماره تماس نامعتبر است."
            return
        }
        guard connectionState.isEncrypted else {
            lastActionError = "اتصال بلوتوث با گوشی اندروید برقرار نیست."
            appendLog("Call blocked: Android not connected.")
            return
        }
        let resolvedSlot = resolveValidSimSlot(simSlot ?? 0)
        guard let data = try? OutgoingBridgeCommand.makeCall(number: cleanNumber, simSlot: resolvedSlot) else { return }
        bleManager.sendEncryptedJson(data)
        activeCallBanner = ActiveCallBanner(
            number: cleanNumber,
            name: resolveContactName(for: cleanNumber),
            state: "offhook"
        )
        appendLog("Dialing \(cleanNumber) on Android via SIM \(resolvedSlot + 1)...")
    }

    private func resolveValidSimSlot(_ requested: Int) -> Int {
        guard let sims = bridgeStatus?.sims, !sims.isEmpty else { return requested }
        if sims.contains(where: { $0.slot == requested }) {
            return requested
        }
        return sims.first?.slot ?? requested
    }

    private func normalizeDialNumber(_ input: String) -> String {
        let normalized = OTPExtractor.normalizeDigits(input)
        var out = ""
        for ch in normalized {
            if ch.isASCII && (ch.isNumber || ch == "+" || ch == "*" || ch == "#") {
                out.append(ch)
            }
        }
        return out
    }

    public func answerIncomingCall() {
        NotificationService.shared.clearIncomingCallNotification()
        if activeCallBanner?.isTest == true {
            if let current = activeCallBanner {
                activeCallBanner = ActiveCallBanner(number: current.number, name: current.name, state: "offhook", isTest: true)
            }
            appendLog("Test call answered in Fallback mode.")
            return
        }
        if let data = try? OutgoingBridgeCommand.answerCall() {
            bleManager.sendEncryptedJson(data)
            appendLog("Sent answer_call command to Android.")
        }
        if let current = activeCallBanner {
            activeCallBanner = ActiveCallBanner(number: current.number, name: current.name, state: "offhook")
        }
        activateDirectAudioSessionIfNeeded()
    }

    public func rejectIncomingCall() {
        NotificationService.shared.clearIncomingCallNotification()
        if activeCallBanner?.isTest == true {
            activeCallBanner = nil
            appendLog("Test call ended.")
            return
        }
        if let data = try? OutgoingBridgeCommand.rejectCall() {
            bleManager.sendEncryptedJson(data)
            appendLog("Sent reject_call command to Android.")
        }
        callKitManager.endActiveCallLocally()
        if usingDirectAudioSession {
            deactivateDirectAudioSession()
        }
        answeredViaCallKit = false
        activeCallBanner = nil
    }

    public func triggerTestCallKit() {
        if callKitManager.isCallKitUnavailable {
            activeCallBanner = ActiveCallBanner(number: "+989120000000", name: "تست SimBridge", state: "ringing", isTest: true)
            NotificationService.shared.postIncomingCallNotification(number: "+989120000000", name: "تست SimBridge")
            appendLog("Triggered Fallback incoming call test (CH/A mode).")
            return
        }
        callKitManager.simulateIncomingCall()
        appendLog("Triggered local incoming call test.")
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
                self.refreshLiveActivityIfRunning()
                if state == .encrypted {
                    self.syncAll(smsLimit: 50, callLimit: 30, includeContacts: self.contacts.isEmpty)
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        self?.probeAndroidAudio()
                    }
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

        callKitManager.onAnswerRequested = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let data = try? OutgoingBridgeCommand.answerCall() else { return }
                self.bleManager.sendEncryptedJson(data)
                self.appendLog("Sent answer_call command to Android.")
            }
        }

        callKitManager.onRejectRequested = { [weak self] in
            Task { @MainActor [weak self] in
                self?.rejectIncomingCall()
            }
        }

        callKitManager.onCallAnswered = { [weak self] number in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.answeredViaCallKit = true
                self.appendLog("CallKit answered call from \(number).")
            }
        }

        callKitManager.onAudioSessionActivated = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAudioSessionActive = true
                if let ready = self.pendingAudioReady {
                    self.startAudioBridge(ready)
                }
            }
        }

        callKitManager.onAudioSessionDeactivated = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isAudioSessionActive = false
                self.usingDirectAudioSession = false
                self.answeredViaCallKit = false
                self.pendingAudioReady = nil
                self.audioClient.stop()
                self.isAudioStreaming = false
            }
        }

        audioClient.onLog = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendLog(line)
            }
        }

        callKitManager.onCallEnded = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.answeredViaCallKit = false
                self.activeCallBanner = nil
            }
        }

        callKitManager.onCallKitError = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.appendLog(msg)
            }
        }

        callKitManager.onIncomingCallFallback = { [weak self] number, displayName in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeCallBanner == nil {
                    self.activeCallBanner = ActiveCallBanner(number: number, name: displayName, state: "ringing", isTest: true)
                    NotificationService.shared.postIncomingCallNotification(number: number, name: displayName)
                }
            }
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

        NotificationService.shared.onAnswerCall = { [weak self] in
            Task { @MainActor [weak self] in
                self?.answerIncomingCall()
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
            refreshLiveActivityIfRunning()

        case .smsReceived(let sms):
            if !messages.contains(where: { $0.id == sms.id || isSameLogicalSms($0, sms) }) {
                messages.append(sms)
                if !sms.isOutgoing {
                    unreadMessageIds.insert(sms.id)
                    applyAppBadgeCount()
                }
                persistCache()
                refreshLiveActivityIfRunning()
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
                persistCache()
                appendLog("Synced \(messages.count) SMS messages.")
            }

        case .contactsSync(let items, let done):
            incomingContactsBuffer.append(contentsOf: items)
            if done {
                contacts = incomingContactsBuffer
                incomingContactsBuffer.removeAll()
                if awaitingFullSyncContacts {
                    awaitingFullSyncContacts = false
                    isSyncing = false
                }
                persistCache()
                appendLog("Synced \(contacts.count) contacts.")
            }

        case .callLogSync(let items, let done):
            incomingCallLogBuffer.append(contentsOf: items)
            if done {
                mergeSyncedCallLogs(incomingCallLogBuffer)
                incomingCallLogBuffer.removeAll()
                if !awaitingFullSyncContacts {
                    isSyncing = false
                }
                persistCache()
                appendLog("Synced \(callLogs.count) call log entries.")
            }

        case .callEvent(let event):
            callKitManager.handleRemoteCallEvent(event)
            switch event.state {
            case "ringing":
                activeCallBanner = ActiveCallBanner(number: event.number, name: event.name, state: event.state)
                NotificationService.shared.postIncomingCallNotification(number: event.number, name: event.name)
            case "offhook":
                NotificationService.shared.clearIncomingCallNotification()
                activeCallBanner = ActiveCallBanner(number: event.number, name: event.name, state: event.state)
                if pendingAudioReady != nil && !isAudioSessionActive && !answeredViaCallKit {
                    activateDirectAudioSessionIfNeeded()
                }
            case "missed":
                NotificationService.shared.clearIncomingCallNotification()
                activeCallBanner = nil
                if usingDirectAudioSession {
                    deactivateDirectAudioSession()
                }
                answeredViaCallKit = false
                NotificationService.shared.postMissedCallNotification(number: event.number, name: event.name)
            case "idle":
                NotificationService.shared.clearIncomingCallNotification()
                activeCallBanner = nil
                if usingDirectAudioSession {
                    deactivateDirectAudioSession()
                }
                answeredViaCallKit = false
            default:
                break
            }
            appendLog("Call state: \(event.state) (\(event.name ?? event.number))")

        case .smsSentAck(let ack):
            lastSmsAck = ack
            if !ack.ok {
                messages.removeAll { $0.id == ack.reqId }
                persistCache()
                let errText = ack.error ?? "ارسال پیامک ناموفق بود."
                lastActionError = errText
                appendLog("SMS send failed: \(errText)")
            } else {
                persistCache()
                appendLog("SMS sent successfully.")
            }
            pendingSmsDrafts.removeValue(forKey: ack.reqId)

        case .callAck(let ack):
            if !ack.ok {
                if activeCallBanner?.state == "offhook" {
                    activeCallBanner = nil
                }
                let errText = ack.error ?? "برقراری تماس از طریق اندروید ناموفق بود."
                lastActionError = errText
                appendLog("Make call failed: \(errText)")
            } else {
                appendLog("Android call initiated.")
            }

        case .audioReady(let info):
            pendingAudioReady = info
            if isAudioSessionActive {
                startAudioBridge(info)
            } else if !answeredViaCallKit {
                appendLog("Android call audio ready (\(info.host):\(info.port)); starting direct audio session.")
                activateDirectAudioSessionIfNeeded()
            } else {
                appendLog("Android call audio ready (\(info.host):\(info.port)); waiting for CallKit session.")
            }

        case .audioStopped:
            pendingAudioReady = nil
            audioClient.stop()
            isAudioStreaming = false
            if usingDirectAudioSession {
                deactivateDirectAudioSession()
            }
            appendLog("Call audio bridge stopped.")

        case .audioCapabilities(let caps):
            audioCapabilities = caps
            appendLog("Android audio: daemon=\(caps.daemonRunning ? "ON" : "OFF") (\(caps.detail))")

        case .unknown(let type):
            appendLog("Ignored unknown message type: \(type)")
        }
    }

    private func startAudioBridge(_ info: AudioReadyInfo) {
        audioClient.start(host: info.host, port: info.port, sessionTokenBase64: info.sessionToken)
        isAudioStreaming = true
    }

    public func toggleSpeaker() {
        let next = !isSpeakerOn
        let session = AVAudioSession.sharedInstance()
        do {
            try session.overrideOutputAudioPort(next ? .speaker : .none)
            isSpeakerOn = next
        } catch {
            appendLog("Speaker switch failed: \(error.localizedDescription)")
        }
    }

    private func activateDirectAudioSessionIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        if session.recordPermission == .undetermined {
            session.requestRecordPermission { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if granted {
                        self.activateDirectAudioSessionIfNeeded()
                    } else {
                        self.appendLog("Microphone permission denied on iPhone.")
                    }
                }
            }
            return
        }
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            try session.setPreferredSampleRate(16000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            if isSpeakerOn {
                try? session.overrideOutputAudioPort(.speaker)
            }
            usingDirectAudioSession = true
            isAudioSessionActive = true
            if let ready = pendingAudioReady, !isAudioStreaming {
                startAudioBridge(ready)
            }
        } catch {
            appendLog("Audio session error: \(error.localizedDescription)")
        }
    }

    private func deactivateDirectAudioSession() {
        pendingAudioReady = nil
        audioClient.stop()
        isAudioStreaming = false
        isAudioSessionActive = false
        usingDirectAudioSession = false
        isSpeakerOn = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func persistCache() {
        cacheStore.save(
            CachedBridgeSnapshot(
                messages: messages,
                contacts: contacts,
                callLogs: callLogs,
                unreadMessageIds: unreadMessageIds
            )
        )
    }

    private func applyAppBadgeCount() {
        UNUserNotificationCenter.current().setBadgeCount(unreadCount) { _ in }
    }

    private func buildSimSummary() -> String {
        guard let sims = bridgeStatus?.sims, !sims.isEmpty else { return "" }
        return sims.map { $0.carrier.isEmpty ? "SIM \($0.slot + 1)" : $0.carrier }.joined(separator: " • ")
    }

    private func refreshLiveActivityIfRunning() {
        guard liveActivityManager.isRunning else {
            isLiveActivityActive = false
            return
        }
        let deviceName = bridgeStatus?.deviceName ?? identity?.deviceName ?? "Android Phone"
        liveActivityManager.startOrUpdate(
            deviceName: deviceName,
            isConnected: connectionState.isConnected,
            isEncrypted: connectionState.isEncrypted,
            battery: bridgeStatus?.battery ?? -1,
            isCharging: bridgeStatus?.charging ?? false,
            simSummary: buildSimSummary(),
            unreadCount: unreadCount
        )
        isLiveActivityActive = true
    }

    private func mergeSyncedMessages(_ synced: [SmsMessageItem]) {
        var list = messages
        var unreadChanged = false

        for item in synced {
            if let idx = list.firstIndex(where: { $0.id == item.id }) {
                list[idx] = item
                continue
            }
            // Replace temporary local UUID draft or sms_received event with canonical Android _id row
            if let dupIdx = list.firstIndex(where: {
                !$0.id.allSatisfy(\.isNumber) && isSameLogicalSms($0, item)
            }) {
                let oldId = list[dupIdx].id
                if unreadMessageIds.remove(oldId) != nil {
                    unreadMessageIds.insert(item.id)
                    unreadChanged = true
                }
                list[dupIdx] = item
                continue
            }
            if !item.id.allSatisfy(\.isNumber),
               list.contains(where: { isSameLogicalSms($0, item) }) {
                continue
            }
            list.append(item)
        }

        if unreadChanged {
            applyAppBadgeCount()
        }
        messages = list.sorted { $0.timestamp < $1.timestamp }
    }

    private func isSameLogicalSms(_ a: SmsMessageItem, _ b: SmsMessageItem) -> Bool {
        guard a.isOutgoing == b.isOutgoing, a.body == b.body else { return false }
        let keyA = PhoneNormalizer.suffixKey(a.address)
        let keyB = PhoneNormalizer.suffixKey(b.address)
        let samePeer = (!keyA.isEmpty && keyA == keyB) ||
            a.address.caseInsensitiveCompare(b.address) == .orderedSame
        guard samePeer else { return false }
        return abs(a.timestamp - b.timestamp) <= 120_000
    }

    private func mergeSyncedCallLogs(_ synced: [CallLogItem]) {
        var byId: [String: CallLogItem] = [:]
        for item in callLogs { byId[item.id] = item }
        for item in synced { byId[item.id] = item }
        callLogs = Array(byId.values.sorted { $0.timestamp > $1.timestamp }.prefix(80))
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
