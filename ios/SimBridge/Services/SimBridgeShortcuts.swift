import AppIntents
import Foundation
import UIKit

struct SendSimBridgeSmsIntent: AppIntent {
    static var title: LocalizedStringResource = "ارسال پیامک با SimBridge"
    static var description = IntentDescription("ارسال پیامک از طریق گوشی اندرویدی متصل به SimBridge")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "شماره گیرنده")
    var recipient: String

    @Parameter(title: "متن پیامک")
    var message: String

    @Parameter(title: "شماره سیم‌کارت (۱ یا ۲)", default: 1)
    var simNumber: Int

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let coordinator = BridgeCoordinator.shared else {
            let msg = "برنامه SimBridge در پس‌زمینه فعال نیست."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
        guard coordinator.connectionState.isEncrypted else {
            let msg = "اتصال بلوتوث با گوشی اندرویدی برقرار نیست."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
        let slot = max(0, min(1, simNumber - 1))
        coordinator.sendSms(to: recipient, body: message, simSlot: slot)
        let okMsg = "پیامک به \(recipient) از سیم‌کارت \(slot + 1) ارسال شد."
        return .result(value: okMsg, dialog: IntentDialog(stringLiteral: okMsg))
    }
}

struct CopyLatestOtpIntent: AppIntent {
    static var title: LocalizedStringResource = "کپی آخرین کد تایید SimBridge"
    static var description = IntentDescription("آخرین کد یک‌بارمصرف یا رمز پویا دریافت‌شده را در کلیپ‌بورد کپی می‌کند")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let coordinator = BridgeCoordinator.shared,
              let otpMsg = coordinator.latestOtpMessage,
              let otp = otpMsg.extractedOtp else {
            let msg = "کد تایید فعالی در ۱۰ دقیقه اخیر پیدا نشد."
            return .result(value: "", dialog: IntentDialog(stringLiteral: msg))
        }
        UIPasteboard.general.string = otp
        let msg = "کد \(otp) از \(otpMsg.displayName) کپی شد."
        return .result(value: otp, dialog: IntentDialog(stringLiteral: msg))
    }
}

struct GetSimBridgeStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "وضعیت اتصال SimBridge"
    static var description = IntentDescription("نمایش وضعیت اتصال بلوتوث، باتری اندروید و آخرین پیامک")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let coordinator = BridgeCoordinator.shared else {
            let msg = "SimBridge در پس‌زمینه باز نیست."
            return .result(value: msg, dialog: IntentDialog(stringLiteral: msg))
        }
        let conn = coordinator.connectionState.isEncrypted ? "متصل و رمزنگاری‌شده" : "قطع"
        let bat = coordinator.bridgeStatus.map { "\($0.battery)%" } ?? "نامشخص"
        let lastSms = coordinator.messages.last.map { "\($0.displayName): \($0.body)" } ?? "پیامکی نیست"
        let summary = "وضعیت: \(conn) | باتری اندروید: \(bat) | آخرین پیامک: \(lastSms)"
        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
    }
}

struct SimBridgeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SendSimBridgeSmsIntent(),
            phrases: ["ارسال پیامک با \(.applicationName)"],
            shortTitle: "ارسال پیامک",
            systemImageName: "paperplane.fill"
        )
        AppShortcut(
            intent: CopyLatestOtpIntent(),
            phrases: ["کپی کد تایید \(.applicationName)"],
            shortTitle: "کپی کد تایید",
            systemImageName: "key.fill"
        )
        AppShortcut(
            intent: GetSimBridgeStatusIntent(),
            phrases: ["وضعیت \(.applicationName)"],
            shortTitle: "وضعیت SimBridge",
            systemImageName: "antenna.radiowaves.left.and.right"
        )
    }
}
