import SwiftUI

@main
struct SimBridgeApp: App {
    @StateObject private var coordinator = BridgeCoordinator()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environmentObject(coordinator)
                .environment(\.layoutDirection, .rightToLeft)
                .onOpenURL { url in
                    coordinator.handleIncomingURL(url)
                }
        }
    }
}
