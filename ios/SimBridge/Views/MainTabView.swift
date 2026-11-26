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
    }

    private func activeCallHeader(_ call: ActiveCallBanner) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(call.state == "ringing" ? "تماس ورودی در اندروید" : "تماس فعال")
                    .font(.caption.bold())
                Text(call.name?.isEmpty == false ? "\(call.name!) (\(call.number))" : call.number)
                    .font(.subheadline)
            }
            Spacer()
            if call.state == "ringing" {
                Button("رد تماس") {
                    coordinator.rejectIncomingCall()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color.green.opacity(0.15))
    }
}
