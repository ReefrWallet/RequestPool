import Foundation

/// A quota refusal, as classified for the provider.
public struct QuotaSignal: Equatable, Sendable {
    /// When the refusal ends.
    public enum End: Equatable, Sendable {
        /// After a delay, such as `Retry-After` in seconds.
        case after(Duration)
        /// At a stated time, such as a daily reset.
        case at(Date)
        /// The provider didn't say. The scheduler chooses the pause.
        case unknown
    }

    /// What ran out.
    public enum Window: Equatable, Sendable {
        /// An allowance is spent or the caller is banned. Pauses the scope; never cuts a rate.
        case period
        /// Too many requests for now. Pauses the scope and cuts its rate.
        case rate
    }

    /// Cost per second the provider says it allows, if it does. Only a rate refusal uses it.
    public var allowedRate: Double?
    /// When the scope may be used again.
    public var end: End
    /// The scope that refused, which need not be the only one the request counts against.
    public var scope: ScopeId
    /// Whether the rate or a longer allowance ran out.
    public var window: Window

    /// A spent allowance or a ban.
    public static func period(_ scope: ScopeId, end: End = .unknown) -> QuotaSignal {
        QuotaSignal(end: end, scope: scope, window: .period)
    }

    /// Too many requests for now, such as HTTP 429.
    ///
    /// The scope never resumes faster than `allowedRate`, which must be positive. Later successes may raise it.
    public static func rate(_ scope: ScopeId, end: End = .unknown, allowedRate: Double? = nil) -> QuotaSignal {
        precondition(allowedRate.map { $0.isFinite && $0 > 0 } ?? true)
        return QuotaSignal(allowedRate: allowedRate, end: end, scope: scope, window: .rate)
    }
}

/// How one attempt ended, as far as scheduling is concerned.
public enum AttemptOutcome: Equatable, Sendable {
    /// A definite reply other than success that isn't about quota.
    case failed
    /// No usable reply; the server may have processed the request.
    case lost
    /// Refused for quota, by HTTP status or inside the reply.
    case quota(QuotaSignal)
    /// A usable reply.
    case success
    /// HTTP 503. Says nothing about quota.
    case unavailable(retryAfter: Duration?)
    /// The request never left this device, for example because no connection could be made.
    case unreachable
}

/// Why a request didn't go out.
public enum WaitFailure: Equatable, Error, Sendable {
    /// The calling task was cancelled.
    case cancelled
    /// The scope is paused for longer than the caller was willing to wait.
    case paused(ScopeId, resumesAt: Date?)
    /// The wait limit passed in the queue, with no scope paused.
    case queueTimeout
    /// The endpoint already has as many streams as its policy allows.
    case streamLimit
    /// The request costs more than its rate scope ever allows at once.
    case tooLarge(largestCost: Double)
}

/// A request that ended while waiting, rather than with a reply.
public enum RequestPoolError: Equatable, Error, Sendable {
    /// Gave up waiting to retry. An earlier attempt reached the transport, so its effect is unknown.
    case interrupted(WaitFailure)
    /// No attempt reached the transport.
    case notSent(WaitFailure)
}
