import Foundation

/// A rate scope with the policy to apply when it is first used.
public struct RateScope: Equatable, Sendable {
    /// What the rate is counted against.
    public let id: ScopeId
    /// How fast requests may go.
    public let policy: RatePolicy

    /// Creates a scope. If several endpoints name the same scope, the first policy used stays.
    public init(_ id: ScopeId, _ policy: RatePolicy) {
        self.id = id
        self.policy = policy
    }
}

/// A period scope with the policy to apply when it is first used.
public struct PeriodScope: Equatable, Sendable {
    /// What the allowance is counted against.
    public let id: ScopeId
    /// The allowance, if the pool counts one.
    public let policy: PeriodPolicy

    /// Creates a scope. If several endpoints name the same scope, the first policy used stays.
    public init(_ id: ScopeId, _ policy: PeriodPolicy = PeriodPolicy()) {
        self.id = id
        self.policy = policy
    }
}

/// A server, the quotas its requests count against, and how it refuses them.
public struct RequestEndpoint: Sendable {
    /// Recognizes a provider's quota refusals. `nil` leaves the reply to ``standardSignal(for:)``.
    ///
    /// Also sees successful HTTP replies, since some providers refuse with status 200. A signal's scope must be
    /// one of the endpoint's own.
    public typealias Classifier = @Sendable (QuotaReply) -> QuotaSignal?

    /// Identifies the request slots.
    public let id: EndpointId
    /// Number of request slots.
    public let policy: EndpointPolicy
    /// Allowances and bans that can pause this endpoint.
    public let periodScopes: [PeriodScope]
    /// The one rate every request here is charged to.
    public let rateScope: RateScope
    private let classifier: Classifier?

    /// Creates an endpoint from its parts.
    public init(
        id: EndpointId,
        policy: EndpointPolicy = EndpointPolicy(),
        rateScope: RateScope,
        periodScopes: [PeriodScope] = [],
        classifier: Classifier? = nil
    ) {
        self.classifier = classifier
        self.id = id
        self.periodScopes = periodScopes
        self.policy = policy
        self.rateScope = rateScope
    }

    /// The endpoint of a URL with no known quotas: slots and rate belong to the origin, allowances and bans to
    /// the whole URL, which may contain an API key.
    public init(
        url: URL,
        policy: EndpointPolicy = EndpointPolicy(),
        rate: RatePolicy = .adaptive(),
        classifier: Classifier? = nil
    ) {
        let origin = Self.origin(of: url)
        self.init(
            id: EndpointId(origin),
            policy: policy,
            rateScope: RateScope(ScopeId(origin), rate),
            periodScopes: [PeriodScope(ScopeId(origin, secret: url.absoluteString))],
            classifier: classifier
        )
    }

    /// Scheme, host and any explicit port of a URL.
    public static func origin(of url: URL) -> String {
        var components = URLComponents()
        components.scheme = url.scheme?.lowercased()
        components.host = url.host()?.lowercased()
        components.port = url.port
        return components.string ?? ""
    }

    /// What a reply says about quota, asking the provider's classifier first.
    public func signal(for reply: QuotaReply) -> QuotaSignal? {
        classifier?(reply) ?? standardSignal(for: reply)
    }

    /// The common conventions: HTTP 429 with `Retry-After`, and the JSON-RPC errors of large node providers.
    public func standardSignal(for reply: QuotaReply) -> QuotaSignal? {
        switch reply {
        case let .http(reply):
            return reply.status == 429 ? .rate(rateScope.id, end: reply.retryAfter) : nil

        case let .rpcError(error):
            guard let refusal = RPCQuota(error) else {
                return nil
            }

            if refusal.isPeriod, let period = periodScopes.first {
                return .period(period.id, end: refusal.end)
            }

            return .rate(rateScope.id, end: refusal.end, allowedRate: refusal.allowedRate)
        }
    }
}

/// A reply to check for a quota refusal.
public enum QuotaReply: Sendable {
    /// A complete HTTP reply of any status.
    case http(HTTPReply)
    /// An error inside a JSON-RPC reply.
    case rpcError(JSONRPCError)
}
