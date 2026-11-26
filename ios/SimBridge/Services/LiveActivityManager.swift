import ActivityKit
import Foundation
#if canImport(SimBridgeShared)
import SimBridgeShared
#endif

@MainActor
final class LiveActivityManager {
    private var currentActivity: Activity<SimBridgeActivityAttributes>?

    var isSupported: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    var isRunning: Bool {
        currentActivity != nil || !Activity<SimBridgeActivityAttributes>.activities.isEmpty
    }

    func startOrUpdate(
        deviceName: String,
        isConnected: Bool,
        isEncrypted: Bool,
        battery: Int,
        isCharging: Bool,
        simSummary: String,
        unreadCount: Int
    ) {
        guard isSupported else { return }

        let state = SimBridgeActivityAttributes.ContentState(
            isConnected: isConnected,
            isEncrypted: isEncrypted,
            battery: battery,
            isCharging: isCharging,
            simSummary: simSummary,
            unreadCount: unreadCount
        )

        if let active = currentActivity ?? Activity<SimBridgeActivityAttributes>.activities.first {
            currentActivity = active
            Task {
                await active.update(.init(state: state, staleDate: nil))
            }
            return
        }

        let attributes = SimBridgeActivityAttributes(deviceName: deviceName)
        do {
            currentActivity = try Activity<SimBridgeActivityAttributes>.request(
                attributes: attributes,
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
        } catch {
            // Live Activities may be disabled in Settings or on simulators without extension
        }
    }

    func endAll() {
        let existing = Activity<SimBridgeActivityAttributes>.activities
        currentActivity = nil
        Task {
            for activity in existing {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
