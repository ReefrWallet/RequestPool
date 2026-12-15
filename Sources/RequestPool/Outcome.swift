import Foundation

/// A quota refusal, as classified for the provider.
public struct QuotaSignal: Equatable, Sendable {
    public enum End: Equatable, Sendable {
        case after(Duration)
        case at(Date)
        case unknown
    }

    public enum Window: Equatable, Sendable {
        /// An allowance is spent or the caller is banned. Pauses the scope; never cuts a rate.
        case period
        /// Too many requests for now. Pauses the scope and cuts its rate.
        case rate
    }

    public var end: End
    public var scope: ScopeId
    public var window: Window

    public static func period(_ scope: ScopeId, end: End = .unknown) -> QuotaSignal {
        QuotaSignal(end: end, scope: scope, window: .period)
    }

    public static func rate(_ scope: ScopeId, end: End = .unknown) -> QuotaSignal {
        QuotaSignal(end: end, scope: scope, window: .rate)
    }
}

/// How one attempt ended, as far as scheduling is concerned.
public enum AttemptOutcome: Equatable, Sendable {
    /// A definite reply other than success that isn't about quota.
    case failed
    /// No usable reply; the server may have processed the request.
    case lost
    case quota(QuotaSignal)
    case success
    /// HTTP 503. Says nothing about quota.
    case unavailable(retryAfter: Duration?)
}

/// Why a request didn't go out.
public enum WaitFailure: Equatable, Error, Sendable {
    case cancelled
    /// The scope is paused for longer than the caller was willing to wait.
    case paused(ScopeId, resumesAt: Date?)
    case queueTimeout
    case streamLimit
    case tooLarge(largestCost: Double)
}

public enum RequestPoolError: Equatable, Error, Sendable {
    /// Gave up waiting to retry. An earlier attempt reached the transport, so its effect is unknown.
    case interrupted(WaitFailure)
    /// No attempt reached the transport.
    case notSent(WaitFailure)
}
