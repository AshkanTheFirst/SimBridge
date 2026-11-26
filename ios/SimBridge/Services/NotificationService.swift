import Foundation
import UIKit
import UserNotifications

public final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = NotificationService()

    public static let smsCategoryId = "SIMBRIDGE_SMS"
    public static let otpCategoryId = "SIMBRIDGE_OTP"
    public static let callCategoryId = "SIMBRIDGE_CALL"

    public static let replyActionId = "REPLY_SMS"
    public static let copyOtpActionId = "COPY_OTP"
    public static let answerCallActionId = "ANSWER_CALL"
    public static let rejectCallActionId = "REJECT_CALL"

    public var onQuickReply: ((_ address: String, _ body: String, _ simSlot: Int) -> Void)?
    public var onAnswerCall: (() -> Void)?
    public var onRejectCall: (() -> Void)?
    public var onOtpCopied: ((_ otp: String) -> Void)?

    private override init() {
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerCategories(on: center)
    }

    private func registerCategories(on center: UNUserNotificationCenter) {
        let replyAction = UNTextInputNotificationAction(
            identifier: Self.replyActionId,
            title: "پاسخ سریع",
            options: [],
            textInputButtonTitle: "ارسال",
            textInputPlaceholder: "متن پیامک..."
        )
        let copyOtpAction = UNNotificationAction(
            identifier: Self.copyOtpActionId,
            title: "کپی کد",
            options: []
        )
        let answerCallAction = UNNotificationAction(
            identifier: Self.answerCallActionId,
            title: "پاسخ",
            options: [.foreground]
        )
        let rejectCallAction = UNNotificationAction(
            identifier: Self.rejectCallActionId,
            title: "رد تماس",
            options: [.destructive]
        )

        let smsCategory = UNNotificationCategory(
            identifier: Self.smsCategoryId,
            actions: [replyAction],
            intentIdentifiers: []
        )
        let otpCategory = UNNotificationCategory(
            identifier: Self.otpCategoryId,
            actions: [copyOtpAction, replyAction],
            intentIdentifiers: []
        )
        let callCategory = UNNotificationCategory(
            identifier: Self.callCategoryId,
            actions: [answerCallAction, rejectCallAction],
            intentIdentifiers: []
        )

        center.setNotificationCategories([smsCategory, otpCategory, callCategory])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        switch response.actionIdentifier {
        case Self.replyActionId:
            if let textResp = response as? UNTextInputNotificationResponse,
               let address = info["address"] as? String {
                let text = textResp.userText.trimmingCharacters(in: .whitespacesAndNewlines)
                let slot = info["simSlot"] as? Int ?? 0
                if !text.isEmpty {
                    DispatchQueue.main.async {
                        self.onQuickReply?(address, text, slot)
                    }
                }
            }

        case Self.copyOtpActionId:
            if let otp = info["otp"] as? String, !otp.isEmpty {
                DispatchQueue.main.async {
                    UIPasteboard.general.string = otp
                    self.onOtpCopied?(otp)
                }
            }

        case Self.answerCallActionId:
            DispatchQueue.main.async {
                self.onAnswerCall?()
            }

        case Self.rejectCallActionId:
            DispatchQueue.main.async {
                self.onRejectCall?()
            }

        default:
            break
        }
        completionHandler()
    }

    public func requestAuthorization(completion: ((Bool) -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                completion?(granted)
            }
        }
    }

    public func checkAuthorizationStatus(completion: @escaping (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                completion(settings.authorizationStatus)
            }
        }
    }

    public func postIncomingSmsNotification(_ sms: SmsMessageItem) {
        let content = UNMutableNotificationContent()
        let otp = sms.extractedOtp
        if let otp {
            content.title = "کد تایید: \(otp) — \(sms.displayName)"
            content.categoryIdentifier = Self.otpCategoryId
        } else {
            content.title = "پیامک از \(sms.displayName)"
            content.categoryIdentifier = Self.smsCategoryId
        }
        content.subtitle = "سیم‌کارت \(sms.simSlot + 1)"
        content.body = sms.body
        content.sound = .default
        content.threadIdentifier = PhoneNormalizer.suffixKey(sms.address)
        content.userInfo = [
            "address": sms.address,
            "simSlot": sms.simSlot,
            "otp": otp ?? ""
        ]

        let request = UNNotificationRequest(
            identifier: "sms-\(sms.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func postIncomingCallNotification(number: String, name: String?) {
        let content = UNMutableNotificationContent()
        content.title = "تماس ورودی"
        content.body = (name?.isEmpty == false) ? "\(name!) (\(number))" : number
        content.sound = .default
        content.categoryIdentifier = Self.callCategoryId
        content.interruptionLevel = .timeSensitive

        let request = UNNotificationRequest(
            identifier: "incoming-call-active",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    public func clearIncomingCallNotification() {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["incoming-call-active"])
    }

    public func postMissedCallNotification(number: String, name: String?) {
        let content = UNMutableNotificationContent()
        content.title = "تماس بی‌پاسخ"
        content.body = (name?.isEmpty == false) ? "\(name!) (\(number))" : number
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "missed-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
