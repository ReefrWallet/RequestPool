/// Which failed attempts may be sent again.
///
/// Spent allowances, bans and lost replies never are. The default everywhere is ``never``, except for GET and
/// HEAD requests.
public struct ReplayPolicy: Equatable, Sendable {
    /// Sends once.
    public static let never = ReplayPolicy(retries: 0)
    /// For requests that change nothing.
    public static let reads = ReplayPolicy(onInBandQuota: true, onThrottled: true, onUnavailable: true)
    /// For submissions whose server recognizes a duplicate: HTTP 429 and 503 only.
    public static let submission = ReplayPolicy(onThrottled: true, onUnavailable: true)
    /// For submissions that may be repeated only after HTTP 429.
    public static let throttledOnly = ReplayPolicy(onThrottled: true)

    /// Whether to repeat after a quota refusal inside a reply, such as a JSON-RPC error.
    public var onInBandQuota: Bool
    /// Whether to repeat after HTTP 429.
    public var onThrottled: Bool
    /// Whether to repeat after HTTP 503.
    public var onUnavailable: Bool
    /// Attempts after the first.
    public var retries: Int

    /// Creates a policy that repeats only in the cases set to `true`.
    public init(
        retries: Int = 3,
        onInBandQuota: Bool = false,
        onThrottled: Bool = false,
        onUnavailable: Bool = false
    ) {
        precondition(retries >= 0)
        self.onInBandQuota = onInBandQuota
        self.onThrottled = onThrottled
        self.onUnavailable = onUnavailable
        self.retries = retries
    }

    func allows(_ outcome: AttemptOutcome, isInBand: Bool, retry: Int) -> Bool {
        guard retry < retries else {
            return false
        }

        return switch outcome {
        case .failed, .lost, .success, .unreachable: false
        case let .quota(signal): signal.window == .rate && (isInBand ? onInBandQuota : onThrottled)
        case .unavailable: onUnavailable
        }
    }
}
