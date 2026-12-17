import Foundation

/// A clock that moves only when told to.
final class ManualClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol {
        fileprivate var offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    private struct Sleeper {
        let continuation: CheckedContinuation<Void, Never>
        let deadline: Instant
    }

    private var current = Instant(offset: .zero)
    private let lock = NSLock()
    private var sleepers: [Sleeper] = []

    var minimumResolution: Duration { .zero }

    var now: Instant {
        lock.withLock { current }
    }

    /// Moves time forward and wakes every sleeper that is due.
    func advance(by duration: Duration) {
        let due = lock.withLock {
            current = current.advanced(by: duration)
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due
        }

        due.forEach { $0.continuation.resume() }
    }

    func sleep(until deadline: Instant, tolerance _: Duration?) async throws {
        await withCheckedContinuation { continuation in
            let isDue = lock.withLock {
                guard deadline > current else {
                    return true
                }

                sleepers.append(Sleeper(continuation: continuation, deadline: deadline))
                return false
            }

            if isDue {
                continuation.resume()
            }
        }
    }
}

/// Waits until `condition` holds, for tests whose tasks need a moment to get there.
nonisolated(nonsending) func eventually(_ condition: nonisolated(nonsending) () async -> Bool) async -> Bool {
    for _ in 0 ..< 2_000 {
        if await condition() {
            return true
        }

        try? await Task.sleep(for: .milliseconds(1))
    }

    return false
}
