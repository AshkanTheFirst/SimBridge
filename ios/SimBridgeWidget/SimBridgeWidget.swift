import ActivityKit
import SwiftUI
import WidgetKit
#if canImport(SimBridgeShared)
import SimBridgeShared
#endif

@main
struct SimBridgeWidgetBundle: WidgetBundle {
    var body: some Widget {
        SimBridgeLiveActivity()
    }
}

struct SimBridgeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: SimBridgeActivityAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: context.state.isEncrypted ? "lock.shield.fill" : "antenna.radiowaves.left.and.right")
                    .font(.title2)
                    .foregroundStyle(context.state.isEncrypted ? .green : .orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.deviceName)
                        .font(.headline)
                    Text(statusLine(context.state))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if context.state.battery >= 0 {
                        Label("\(context.state.battery)%", systemImage: context.state.isCharging ? "battery.100.bolt" : "battery.75")
                            .font(.subheadline.bold())
                    }
                    if context.state.unreadCount > 0 {
                        Text("\(context.state.unreadCount) پیامک نخونده")
                            .font(.caption2.bold())
                            .foregroundStyle(.blue)
                    }
                }
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(
                        context.state.isEncrypted ? "متصل" : "در حال اتصال",
                        systemImage: context.state.isEncrypted ? "lock.shield.fill" : "antenna.radiowaves.left.and.right"
                    )
                    .font(.caption.bold())
                    .foregroundStyle(context.state.isEncrypted ? .green : .orange)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.state.battery >= 0 {
                        Label(
                            "\(context.state.battery)%",
                            systemImage: context.state.isCharging ? "battery.100.bolt" : "battery.75"
                        )
                        .font(.caption.bold())
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(context.attributes.deviceName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !context.state.simSummary.isEmpty {
                            Text(context.state.simSummary)
                                .font(.caption2)
                        }
                        if context.state.unreadCount > 0 {
                            Text("• \(context.state.unreadCount) نخونده")
                                .font(.caption2.bold())
                                .foregroundStyle(.blue)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isEncrypted ? "antenna.radiowaves.left.and.right" : "exclamationmark.triangle")
                    .foregroundStyle(context.state.isEncrypted ? .green : .orange)
            } compactTrailing: {
                if context.state.battery >= 0 {
                    Text("\(context.state.battery)%")
                        .font(.caption2.bold().monospacedDigit())
                } else {
                    Text(context.state.unreadCount > 0 ? "\(context.state.unreadCount)" : "--")
                        .font(.caption2.bold())
                }
            } minimal: {
                Image(systemName: context.state.isEncrypted ? "antenna.radiowaves.left.and.right" : "wifi.slash")
                    .foregroundStyle(context.state.isEncrypted ? .green : .orange)
            }
        }
    }

    private func statusLine(_ state: SimBridgeActivityAttributes.ContentState) -> String {
        if !state.isEncrypted {
            return state.isConnected ? "در حال احراز هویت..." : "در انتظار اتصال بلوتوث"
        }
        return state.simSummary.isEmpty ? "متصل و رمزنگاری‌شده" : state.simSummary
    }
}
