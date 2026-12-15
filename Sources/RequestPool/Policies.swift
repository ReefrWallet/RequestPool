import Foundation

/// Request slots of one endpoint.
public struct EndpointPolicy: Equatable, Sendable {
    /// Extra slots only critical requests can use.
    public var criticalSlots: Int
    public var openStreams: Int
    public var openingStreams: Int
    public var slots: Int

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
    public struct Limit: Equatable, Sendable {
        public let burst: Double
        public let perSecond: Double

        public init(perSecond: Double, burst: Double) {
            precondition(perSecond.isFinite && perSecond > 0 && burst.isFinite && burst > 0)
            self.burst = burst
            self.perSecond = perSecond
        }
    }

    public enum Oversize: Equatable, Sendable {
        case reject
        case split
    }

    /// Lowest rate that throttling reaches.
    public let floor: Double
    public let largestCost: Double
    /// `nil` when the server's limit isn't known: only slots hold requests back until it complains.
    public let limit: Limit?
    public let oversize: Oversize

    public static func adaptive(
        floor: Double = 0.25,
        largestCost: Double = 1,
        oversize: Oversize = .reject
    ) -> RatePolicy {
        RatePolicy(floor: floor, largestCost: largestCost, limit: nil, oversize: oversize)
    }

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
    public enum Period: String, Codable, Sendable {
        case day
        case month
    }

    public struct Allowance: Equatable, Sendable {
        public let credits: Int
        public let period: Period

        public init(credits: Int, per period: Period) {
            precondition(credits > 0)
            self.credits = credits
            self.period = period
        }
    }

    /// Credits counted here; `nil` relies on the provider's refusals alone.
    public let allowance: Allowance?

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
