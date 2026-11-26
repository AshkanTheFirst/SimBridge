import ActivityKit
import Foundation

public struct SimBridgeActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var isConnected: Bool
        public var isEncrypted: Bool
        public var battery: Int
        public var isCharging: Bool
        public var simSummary: String
        public var unreadCount: Int

        public init(
            isConnected: Bool,
            isEncrypted: Bool,
            battery: Int,
            isCharging: Bool,
            simSummary: String,
            unreadCount: Int
        ) {
            self.isConnected = isConnected
            self.isEncrypted = isEncrypted
            self.battery = battery
            self.isCharging = isCharging
            self.simSummary = simSummary
            self.unreadCount = unreadCount
        }
    }

    public var deviceName: String

    public init(deviceName: String) {
        self.deviceName = deviceName
    }
}
