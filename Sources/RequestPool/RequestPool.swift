import Foundation

/// Schedules requests against rate-limited servers.
///
/// Requests go through a ``RequestChannel``. All channels of a pool share its slots, rates and pauses.
public final class RequestPool: Sendable {
    /// The pool an app and its libraries share. Pauses and allowance counts survive a relaunch.
    public static let shared = RequestPool(storage: .applicationSupport)

    /// Where long pauses and allowance counts are kept.
    public enum Storage: Equatable, Sendable {
        /// A file in this app's Application Support folder.
        case applicationSupport
        /// A file of your choice.
        case file(URL)
        /// Nowhere: they are forgotten with the pool.
        case none
    }

    let board = StatusBoard()
    let scheduler: RequestScheduler<ContinuousClock>
    let session: URLSession
    let tagsRequests: Bool

    /// Creates a pool.
    ///
    /// - Parameters:
    ///   - session: Sends HTTP requests that don't bring their own session.
    ///   - storage: Where to keep long pauses and allowance counts.
    ///   - tagsRequests: Adds the channel's and priority's names as headers, for a test server to log. Never
    ///     set it for real servers.
    public init(session: URLSession? = nil, storage: Storage = .none, tagsRequests: Bool = false) {
        self.session = session ?? URLSession(configuration: Self.defaultConfiguration)
        self.tagsRequests = tagsRequests
        scheduler = RequestScheduler(
            clock: ContinuousClock(),
            store: FileStore(storage),
            onLimits: { [board] in board.setLimits($0) }
        )
    }

    /// A configuration whose connection limit leaves the scheduling to the pool. iOS allows only four per host
    /// by default, so critical requests would queue again.
    public static var defaultConfiguration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 32
        return configuration
    }

    // MARK: - Channels

    /// The channel with this name. Channels of one priority take turns.
    public func channel(_ name: String) -> RequestChannel {
        board.add(name)
        return RequestChannel(name: name, pool: self)
    }

    /// Forgets a channel's status, for example when its account is deleted. Its requests keep running.
    public func removeChannel(_ name: String) {
        board.remove(name)
    }

    // MARK: - Status

    /// What all channels are doing.
    public var status: RequestStatus {
        board.status(nil)
    }

    /// The current status, then every change. A slow reader gets only the latest.
    public var statusUpdates: AsyncStream<RequestStatus> {
        board.updates(nil)
    }

    // MARK: - Allowances

    /// How much of an allowance is gone; `nil` if the scope has none.
    public func usage(of scope: PeriodScope) async -> AllowanceUsage? {
        await scheduler.usage(of: scope)
    }

    /// Replaces an allowance's count with the provider's own.
    ///
    /// - Returns: `false` if a request was in flight or the scope isn't in use, so nothing changed.
    @discardableResult
    public func reconcile(_ scope: PeriodScope, used: Int) async -> Bool {
        _ = await scheduler.usage(of: scope)
        return await scheduler.reconcile(scope.id, spent: used)
    }
}
