import SwiftUI
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @State private var confirmUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                Section("اطلاعات جفت‌سازی") {
                    if let id = coordinator.identity {
                        LabeledContent("نام دستگاه", value: id.deviceName)
                        LabeledContent("شناسه", value: id.deviceId)
                        LabeledContent("UUID بلوتوث", value: id.peripheralUUIDString ?? "در انتظار کشف")
                        LabeledContent("اندازه Chunk", value: "\(coordinator.chunkPayloadBytes) بایت")
                    } else {
                        Text("دستگاهی جفت نشده است.")
                            .foregroundStyle(.secondary)
                    }
                }

                Section("اعلان‌ها، پاسخ سریع و میانبرها") {
                    LabeledContent("وضعیت اعلان‌ها", value: notificationLabel)
                    if coordinator.notificationStatus != .authorized {
                        Button("درخواست مجوز اعلان") {
                            coordinator.requestNotifications()
                        }
                    }
                    Toggle("کپی خودکار کد تایید (OTP) هنگام دریافت", isOn: $coordinator.autoCopyOtp)
                    Text("با نگه داشتن یا کشیدن نوتیفیکیشن پیامک می‌توانید مستقیم پاسخ دهید یا کد بانکی را کپی کنید. همچنین دستورات «ارسال پیامک با SimBridge» و «کپی آخرین کد تایید» در برنامه Shortcuts آیفون (و دکمه Action / Control Center) در دسترس هستند.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("CallKit تماس‌های ورودی اندروید را به‌صورت صفحه تماس بومی آیفون نمایش می‌دهد. برای مکالمه صوتی، از اسپیکر اندروید یا هندزفری بلوتوث متصل به اندروید استفاده کنید؛ رد تماس از روی آیفون مستقیماً تماس را در اندروید قطع می‌کند.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("پروتکل رمزنگاری") {
                    Text("تبادل کلید P-256 ECDH + تایید هویت PSK با HMAC-SHA256 + استخراج کلید HKDF-SHA256 + رمزنگاری سرتاسری AES-256-GCM روی BLE GATT.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if coordinator.identity != nil {
                    Section {
                        Button("حذف جفت‌سازی و پاک کردن کلید", role: .destructive) {
                            confirmUnpair = true
                        }
                    }
                }
            }
            .navigationTitle("تنظیمات")
            .confirmationDialog(
                "آیا از حذف کلید جفت‌سازی مطمئن هستید؟",
                isPresented: $confirmUnpair,
                titleVisibility: .visible
            ) {
                Button("حذف جفت‌سازی", role: .destructive) {
                    coordinator.unpair()
                }
                Button("لغو", role: .cancel) {}
            }
        }
    }

    private var notificationLabel: String {
        switch coordinator.notificationStatus {
        case .authorized: return "فعال"
        case .denied: return "رد شده (در Settings فعال کنید)"
        case .provisional: return "موقت"
        case .ephemeral: return "محدود"
        case .notDetermined: return "نامشخص"
        @unknown default: return "نامشخص"
        }
    }
}
