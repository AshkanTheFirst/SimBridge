import AVFoundation
import CallKit
import Foundation

public final class CallKitManager: NSObject {
    private let provider: CXProvider
    private let callController = CXCallController()
    private let stateQueue = DispatchQueue(label: "com.simbridge.ios.callkit")

    private var activeCallUUID: UUID?
    private var activeNumber: String?
    private var isAnsweredLocally = false
    public private(set) var isCallKitUnavailable = false
    private var didLogUnavailable = false

    public var onAnswerRequested: (() -> Void)?
    public var onRejectRequested: (() -> Void)?
    public var onCallAnswered: ((String) -> Void)?
    public var onCallEnded: (() -> Void)?
    public var onCallKitError: ((String) -> Void)?
    public var onIncomingCallFallback: ((_ number: String, _ displayName: String?) -> Void)?
    public var onAudioSessionActivated: (() -> Void)?
    public var onAudioSessionDeactivated: (() -> Void)?

    public override init() {
        let config = CXProviderConfiguration()
        config.supportsVideo = false
        config.maximumCallGroups = 1
        config.maximumCallsPerCallGroup = 1
        config.supportedHandleTypes = [.phoneNumber, .generic]
        config.includesCallsInRecents = true

        self.provider = CXProvider(configuration: config)
        super.init()
        self.provider.setDelegate(self, queue: nil)
    }

    deinit {
        provider.invalidate()
    }

    public func handleRemoteCallEvent(_ event: CallEvent) {
        stateQueue.async {
            switch event.state {
            case "ringing":
                self.reportIncomingCallInternal(number: event.number, displayName: event.name)
            case "offhook":
                if let uuid = self.activeCallUUID, !self.isAnsweredLocally {
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .answeredElsewhere)
                    self.clearActiveCall()
                }
            case "missed":
                if let uuid = self.activeCallUUID {
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .unanswered)
                    self.clearActiveCall()
                }
            case "idle":
                if let uuid = self.activeCallUUID {
                    self.provider.reportCall(with: uuid, endedAt: Date(), reason: .remoteEnded)
                    self.clearActiveCall()
                }
            default:
                break
            }
        }
    }

    public func simulateIncomingCall(number: String = "+989120000000", displayName: String = "تست SimBridge") {
        stateQueue.async {
            self.reportIncomingCallInternal(number: number, displayName: displayName)
        }
    }

    public func endActiveCallLocally() {
        stateQueue.async {
            guard let uuid = self.activeCallUUID else { return }
            let action = CXEndCallAction(call: uuid)
            let tx = CXTransaction(action: action)
            self.callController.request(tx) { _ in }
        }
    }

    private func reportIncomingCallInternal(number: String, displayName: String?) {
        let cleanNumber = number.isEmpty ? "Unknown" : number
        if isCallKitUnavailable {
            DispatchQueue.main.async {
                self.onIncomingCallFallback?(cleanNumber, displayName)
            }
            return
        }

        let handleType: CXHandle.HandleType = cleanNumber.contains(where: { $0.isNumber }) ? .phoneNumber : .generic

        if let existingUUID = activeCallUUID {
            if activeNumber == cleanNumber {
                return
            }
            if activeNumber == "Unknown" && cleanNumber != "Unknown" {
                let updated = CXCallUpdate()
                updated.remoteHandle = CXHandle(type: handleType, value: cleanNumber)
                updated.localizedCallerName = (displayName?.isEmpty == false) ? displayName : cleanNumber
                activeNumber = cleanNumber
                provider.reportCall(with: existingUUID, updated: updated)
                return
            }
            provider.reportCall(with: existingUUID, endedAt: Date(), reason: .remoteEnded)
            clearActiveCall(notifyEnd: false)
        }

        let uuid = UUID()
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: handleType, value: cleanNumber)
        update.localizedCallerName = (displayName?.isEmpty == false) ? displayName : cleanNumber
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false

        activeCallUUID = uuid
        activeNumber = cleanNumber
        isAnsweredLocally = false

        provider.reportNewIncomingCall(with: uuid, update: update) { error in
            if let error {
                let nsErr = error as NSError
                let desc = error.localizedDescription
                var shouldLogUnavailable = false
                self.stateQueue.async {
                    if self.activeCallUUID == uuid {
                        self.clearActiveCall(notifyEnd: false)
                    }
                    if nsErr.domain.hasPrefix("com.apple.CallKit.error") && (nsErr.code == 0 || nsErr.code == 1) {
                        self.isCallKitUnavailable = true
                        if !self.didLogUnavailable {
                            self.didLogUnavailable = true
                            shouldLogUnavailable = true
                        }
                    } else {
                        shouldLogUnavailable = true
                    }
                    DispatchQueue.main.async {
                        if shouldLogUnavailable {
                            let msg = self.isCallKitUnavailable
                                ? "CallKit روی این دستگاه غیرفعال است (مدل CH/A)؛ اعلان جایگزین فعال شد."
                                : "CallKit failed: \(desc)"
                            self.onCallKitError?(msg)
                        }
                        self.onIncomingCallFallback?(cleanNumber, displayName)
                    }
                }
            }
        }
    }

    private func clearActiveCall(notifyEnd: Bool = true) {
        activeCallUUID = nil
        activeNumber = nil
        isAnsweredLocally = false
        if notifyEnd {
            DispatchQueue.main.async {
                self.onCallEnded?()
            }
        }
    }
}

extension CallKitManager: CXProviderDelegate {
    public func providerDidReset(_ provider: CXProvider) {
        stateQueue.async {
            self.clearActiveCall()
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        stateQueue.async {
            guard self.activeCallUUID == action.callUUID else {
                action.fail()
                return
            }
            self.isAnsweredLocally = true
            let number = self.activeNumber ?? ""
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
            try? session.setPreferredSampleRate(16000)
            try? session.setPreferredIOBufferDuration(0.02)
            DispatchQueue.main.async {
                self.onAnswerRequested?()
                self.onCallAnswered?(number)
            }
            action.fulfill()
        }
    }

    public func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        DispatchQueue.main.async {
            self.onAudioSessionActivated?()
        }
    }

    public func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        DispatchQueue.main.async {
            self.onAudioSessionDeactivated?()
        }
    }

    public func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        stateQueue.async {
            guard self.activeCallUUID == action.callUUID else {
                action.fulfill()
                return
            }
            let shouldRejectOnAndroid = !self.isAnsweredLocally
            self.clearActiveCall()
            if shouldRejectOnAndroid {
                DispatchQueue.main.async {
                    self.onRejectRequested?()
                }
            }
            action.fulfill()
        }
    }
}
