import Foundation
import Observation

/// The live status of a channel or pool, for SwiftUI. Changes at most four times a second.
@MainActor
@Observable
public final class StatusModel {
    private static let interval = Duration.milliseconds(250)

    /// The latest status.
    public private(set) var status: RequestStatus
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Follows one channel.
    public convenience init(_ channel: RequestChannel) {
        self.init(status: channel.status, updates: channel.statusUpdates)
    }

    /// Follows every channel of a pool.
    public convenience init(_ pool: RequestPool) {
        self.init(status: pool.status, updates: pool.statusUpdates)
    }

    private init(status: RequestStatus, updates: AsyncStream<RequestStatus>) {
        self.status = status
        task = Task { [weak self] in
            for await status in updates {
                self?.update(status)
                // The stream keeps the latest status meanwhile.
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    deinit {
        task?.cancel()
    }

    private func update(_ status: RequestStatus) {
        if status != self.status {
            self.status = status
        }
    }
}
