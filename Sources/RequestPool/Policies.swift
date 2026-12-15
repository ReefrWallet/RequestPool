import Foundation

/// Request slots of one endpoint.
public struct EndpointPolicy: Equatable, Sendable {
    /// Extra slots only critical requests can use.
    public var criticalSlots: Int
    /// Streams that may exist at once, counting those still opening or waiting to.
    public var openStreams: Int
    /// Streams that may be opening at once.
    public var openingStreams: Int
    /// Requests of any priority that may run at once.
    public var slots: Int

    /// Creates a policy. Streams never use request slots.
    public init(slots: Int = 6, criticalSlots: Int = 2, openingStreams: Int = 2, openStreams: Int = 50) {
        precondition(slots > 0 && criticalSlots >= 0 && openingStreams > 0 && openStreams > 0)
        self.criticalSlots = criticalSlots
        self.openStreams = openStreams
        self.openingStreams = openingStreams
        self.slots = slots
    }
}

/// Token bucket of one rate scope, in the provider's own units.
public struct RatePolicy: Equatable, Sendable {
    /// A rate the server is known to allow.
    public struct Limit: Equatable, Sendable {
        /// Most cost that may be admitted at one moment.
        public let burst: Double
        /// Cost allowed per second.
        public let perSecond: Double

        /// Creates a limit. Over any time `t`, at most `burst + perSecond * t` is admitted.
        public init(perSecond: Double, burst: Double) {
            precondition(perSecond.isFinite && perSecond > 0 && burst.isFinite && burst > 0)
            self.burst = burst
            self.perSecond = perSecond
        }
    }

    /// What to do with a batch that costs more than ``RatePolicy/largestCost``.
    public enum Oversize: Equatable, Sendable {
        /// Refuse it before sending.
        case reject
        /// Send it as several batches. See ``RatePolicy/batches(callCount:)``.
        case split
    }

    /// Lowest rate that throttling reaches.
    public let floor: Double
    /// Most that one request may cost.
    public let largestCost: Double
    /// `nil` when the server's limit isn't known: only slots hold requests back until it complains.
    public let limit: Limit?
    /// How larger batches are handled.
    public let oversize: Oversize

    /// A policy for a server whose limit isn't known.
    public static func adaptive(
        floor: Double = 0.25,
        largestCost: Double = 1,
        oversize: Oversize = .reject
    ) -> RatePolicy {
        RatePolicy(floor: floor, largestCost: largestCost, limit: nil, oversize: oversize)
    }

    /// A policy for a server with a known limit.
    ///
    /// - Parameter floor: Defaults to an eighth of `perSecond`.
    public static func known(
        perSecond: Double,
        burst: Double,
        floor: Double? = nil,
        largestCost: Double = 1,
        oversize: Oversize = .reject
    ) -> RatePolicy {
        precondition(largestCost <= burst, "A request may never cost more than the burst")
        let floor = floor ?? perSecond / 8
        precondition(floor < perSecond, "The floor must be below the limit")
        return RatePolicy(
            floor: floor,
            largestCost: largestCost,
            limit: Limit(perSecond: perSecond, burst: burst),
            oversize: oversize
        )
    }

    private init(floor: Double, largestCost: Double, limit: Limit?, oversize: Oversize) {
        precondition(floor.isFinite && floor > 0 && largestCost.isFinite && largestCost > 0)
        self.floor = floor
        self.largestCost = largestCost
        self.limit = limit
        self.oversize = oversize
    }

    /// Batch sizes to send for `callCount` calls of cost 1, or `nil` if they can't be sent.
    public func batches(callCount: Int) -> [Int]? {
        guard Double(callCount) > largestCost else {
            return [callCount]
        }

        let size = Int(largestCost)

        guard oversize == .split, size > 0 else {
            return nil
        }

        return stride(from: 0, to: callCount, by: size).map { min(size, callCount - $0) }
    }
}

/// A daily or monthly allowance, or a ban. Never affects the rate.
public struct PeriodPolicy: Equatable, Sendable {
    /// How often an allowance renews, in UTC.
    public enum Period: String, Codable, Sendable {
        /// Renews at midnight.
        case day
        /// Renews at midnight on the first.
        case month
    }

    /// Requests allowed per day or month. Only successful or lost ones use a credit.
    public struct Allowance: Equatable, Sendable {
        /// Requests allowed per period.
        public let credits: Int
        /// How often the credits renew.
        public let period: Period

        /// Creates an allowance.
        public init(credits: Int, per period: Period) {
            precondition(credits > 0)
            self.credits = credits
            self.period = period
        }
    }

    /// Credits counted here; `nil` relies on the provider's refusals alone.
    public let allowance: Allowance?

    /// Creates a policy, by default one that only follows the provider's refusals.
    public init(allowance: Allowance? = nil) {
        self.allowance = allowance
    }
}

extension PeriodPolicy.Period {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    /// The UTC day or month containing `date`.
    func interval(containing date: Date) -> DateInterval {
        // Never nil for a Gregorian day or month.
        Self.calendar.dateInterval(of: self == .day ? .day : .month, for: date)!
    }
}

/// What to do when credit reaches its cap while the held request still waits for a slot.
public enum CreditCapRule: String, CaseIterable, Sendable {
    /// Critical requests of that scope stop until the held request starts.
    case limitCritical
    /// Excess credit is lost: the weighted share holds only while ordinary slots free up.
    case qualifyShare
}
