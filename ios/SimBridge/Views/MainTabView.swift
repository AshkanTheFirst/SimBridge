import SwiftUI

struct MainTabView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @State private var selectedTab = 0
    @State private var prefillRecipient: String?

    var body: some View {
        VStack(spacing: 0) {
            if let call = coordinator.activeCallBanner {
                activeCallHeader(call)
            }

            TabView(selection: $selectedTab) {
                DashboardView()
                    .tabItem {
                        Label("وضعیت", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .tag(0)

                MessagesView(prefillRecipient: $prefillRecipient)
                    .tabItem {
                        Label("پیامک‌ها", systemImage: "message.fill")
                    }
                    .badge(coordinator.unreadCount)
                    .tag(1)

                CallsAndContactsView { phone in
                    prefillRecipient = phone
                    selectedTab = 1
                }
                .tabItem {
                    Label("تماس و مخاطبین", systemImage: "phone.fill")
                }
                .tag(2)

                SettingsView()
                    .tabItem {
                        Label("تنظیمات", systemImage: "gearshape.fill")
                    }
                    .tag(3)
            }
        }
        .alert("خطا", isPresented: Binding(
            get: { coordinator.lastActionError != nil },
            set: { if !$0 { coordinator.lastActionError = nil } }
        )) {
            Button("باشه", role: .cancel) {
                coordinator.lastActionError = nil
            }
        } message: {
            Text(coordinator.lastActionError ?? "")
        }
    }

    private func activeCallHeader(_ call: ActiveCallBanner) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle(for: call))
                    .font(.caption.bold())
                Text(call.name?.isEmpty == false ? "\(call.name!) (\(call.number))" : call.number)
                    .font(.subheadline)
            }
            Spacer()
            if call.state == "ringing" {
                Button("پاسخ") {
                    coordinator.answerIncomingCall()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)

                Button("رد تماس") {
                    coordinator.rejectIncomingCall()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            } else if call.state == "offhook" {
                if !call.isTest {
                    Button {
                        coordinator.toggleSpeaker()
                    } label: {
                        Image(systemName: coordinator.isSpeakerOn ? "speaker.wave.3.fill" : "speaker.slash.fill")
                    }
                    .buttonStyle(.bordered)
                }

                Button("پایان تماس") {
                    coordinator.rejectIncomingCall()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(call.state == "offhook" ? Color.blue.opacity(0.15) : Color.green.opacity(0.15))
    }

    private func headerTitle(for call: ActiveCallBanner) -> String {
        if call.state == "ringing" {
            return call.isTest ? "تست تماس ورودی (حالت جایگزین)" : "تماس ورودی در اندروید"
        }
        if call.isTest {
            return "تست تماس فعال"
        }
        return coordinator.isAudioStreaming ? "تماس فعال (انتقال صدا برقرار است)" : "تماس فعال در اندروید"
    }
}
