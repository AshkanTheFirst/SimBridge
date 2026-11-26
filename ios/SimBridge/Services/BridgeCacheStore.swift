import Foundation

public struct CachedBridgeSnapshot: Codable {
    public var messages: [SmsMessageItem]
    public var contacts: [ContactItem]
    public var callLogs: [CallLogItem]
    public var unreadMessageIds: Set<String>

    public init(
        messages: [SmsMessageItem] = [],
        contacts: [ContactItem] = [],
        callLogs: [CallLogItem] = [],
        unreadMessageIds: Set<String> = []
    ) {
        self.messages = messages
        self.contacts = contacts
        self.callLogs = callLogs
        self.unreadMessageIds = unreadMessageIds
    }
}

public final class BridgeCacheStore {
    private let fileURL: URL

    public init(directory: URL? = nil) {
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            baseDir = appSupport.appendingPathComponent("SimBridge", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.fileURL = baseDir.appendingPathComponent("cache_v1.json")
    }

    public func load() -> CachedBridgeSnapshot {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(CachedBridgeSnapshot.self, from: data) else {
            return CachedBridgeSnapshot()
        }
        return snapshot
    }

    public func save(_ snapshot: CachedBridgeSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
