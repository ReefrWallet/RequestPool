import Foundation

/// A pause or a reduced rate, as shown to the user.
public enum ScopeLimit: Equatable, Sendable {
    /// No requests go out until `resumesAt`, or until a trial request succeeds if that isn't known.
    case paused(resumesAt: Date?)
    /// Below the normal rate by this factor, or by an unknown one. Stays until enough requests succeed, so an
    /// idle scope can remain slowed.
    case slowed(share: Double?)

    var resumesAt: Date? {
        if case let .paused(resumesAt) = self {
            resumesAt
        } else {
            nil
        }
    }
}

/// How much of a counted allowance is gone.
public struct AllowanceUsage: Equatable, Sendable {
    /// Requests allowed per period.
    public let credits: Int
    /// When the count starts over.
    public let renewsAt: Date
    /// Requests spent or in flight.
    public let used: Int
}

/// Why an activity failed.
public struct ActivityFailure: Equatable, Sendable {
    /// When it failed.
    public let date: Date
    /// What its operation threw.
    public let error: any Error

    /// Compares dates and descriptions, since errors can't be compared.
    public static func == (lhs: ActivityFailure, rhs: ActivityFailure) -> Bool {
        lhs.date == rhs.date && lhs.error.localizedDescription == rhs.error.localizedDescription
    }
}

/// One named activity of a channel, such as refreshing balances.
public struct ActivityStatus: Equatable, Identifiable, Sendable {
    /// Identifies an activity across channels.
    public struct Key: Hashable, Sendable {
        /// The activity's name.
        public let activity: String
        /// The channel's name.
        public let channel: String
    }

    /// The activity and its channel.
    public let id: Key
    /// Requests settled since the activity last started.
    public internal(set) var finished = 0
    /// Whether the activity is running, even between requests.
    public internal(set) var isRunning = false
    /// The last failure; `nil` once a later run succeeds.
    public internal(set) var lastFailure: ActivityFailure?
    /// When it last completed without throwing.
    public internal(set) var lastSuccess: Date?
    /// Requests waiting for admission.
    public internal(set) var queued = 0
    /// Requests sent and not answered yet.
    public internal(set) var running = 0
}

/// What a channel, or the whole pool, is doing.
public struct RequestStatus: Equatable, Sendable {
    /// Every activity seen so far, by channel and name.
    public internal(set) var activities: [ActivityStatus] = []
    /// Paused and slowed scopes among those used so far.
    public internal(set) var limits: [ScopeId: ScopeLimit] = [:]
    /// Requests waiting for admission, in activities or not. Streams aren't counted.
    public internal(set) var queued = 0
    /// Requests sent and not answered yet. Streams aren't counted.
    public internal(set) var running = 0
    /// Servers whose last reply was HTTP 503, or that couldn't be reached.
    public internal(set) var unavailable: Set<EndpointId> = []

    /// Creates the status of an idle channel.
    public init() {}

    /// Whether any activity or request is under way.
    public var isActive: Bool {
        queued + running > 0 || activities.contains(where: \.isRunning)
    }
}
