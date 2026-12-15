import Synchronization

/// Decides the race between cancelling a request and handing it to the transport.
///
/// Both go through one lock: after ``cancel()`` nothing can be dispatched, and after ``claimDispatch()`` the
/// request counts as possibly sent.
final class DispatchTicket: Sendable {
    private struct State {
        var dispatches = 0
        var isCancelled = false
    }

    private let state = Mutex(State())

    var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    /// Whether any attempt may have reached the server.
    var wasDispatched: Bool {
        state.withLock { $0.dispatches > 0 }
    }

    func cancel() {
        state.withLock { $0.isCancelled = true }
    }

    func claimDispatch() -> Bool {
        state.withLock {
            guard !$0.isCancelled else {
                return false
            }

            $0.dispatches += 1
            return true
        }
    }
}
