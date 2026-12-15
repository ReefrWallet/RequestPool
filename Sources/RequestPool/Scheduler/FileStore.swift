import Foundation
import os

/// Keeps the snapshot in a JSON file.
struct FileStore: SchedulerStore {
    private static let logger = Logger(subsystem: "RequestPool", category: "FileStore")

    let url: URL

    /// `nil` if nothing is to be kept.
    init?(_ storage: RequestPool.Storage) {
        switch storage {
        case .applicationSupport:
            // Outside a sandbox, all apps share one folder.
            url = URL.applicationSupportDirectory
                .appending(path: Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
                .appending(path: "RequestPool.json")
        case let .file(url):
            self.url = url
        case .none:
            return nil
        }
    }

    func load() -> SchedulerSnapshot? {
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }

        do {
            return try JSONDecoder().decode(SchedulerSnapshot.self, from: data)
        } catch {
            Self.logger.error("Can't read saved limits: \(error.localizedDescription)")
            return nil
        }
    }

    func save(_ snapshot: SchedulerSnapshot) {
        do {
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: url, options: .atomic)
        } catch {
            Self.logger.error("Can't save limits: \(error.localizedDescription)")
        }
    }
}
