import Foundation
import UserNotifications

public final class NotificationService: NSObject {
    public static let shared = NotificationService()

    private override init() {
        super.init()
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
        content.title = "پیامک از \(sms.displayName)"
        content.body = sms.body
        content.sound = .default
        content.threadIdentifier = PhoneNormalizer.suffixKey(sms.address)

        let request = UNNotificationRequest(
            identifier: "sms-\(sms.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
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
