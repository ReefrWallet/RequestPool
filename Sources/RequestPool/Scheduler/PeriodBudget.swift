import Foundation

/// A daily or monthly allowance, or a ban. Works in dates, since resets do.
package struct PeriodBudget: Sendable {
    private enum Tuning {
        static let firstTrial: TimeInterval = 3600
        static let lastTrial: TimeInterval = 24 * 3600
    }

    package struct Usage: Codable, Equatable, Sendable {
        var periodStart: Date
        package fileprivate(set) var reserved = 0
        package fileprivate(set) var spent = 0
    }

    package let policy: PeriodPolicy
    package private(set) var pausedUntil: Date?
    package private(set) var usage: Usage?
    /// Delay before the next trial while the end of the pause is unknown; `nil` if it is known.
    package private(set) var trialDelay: TimeInterval?

    private var pausedAt: Time = .zero
    private var trialId: RequestId?

    init(policy: PeriodPolicy, date: Date) {
        self.policy = policy
        usage = policy.allowance.map { Usage(periodStart: $0.period.interval(containing: date).start) }
    }

    /// Whether every credit is spent or reserved.
    private var isSpent: Bool {
        guard let allowance = policy.allowance, let usage else {
            return false
        }

        return usage.spent + usage.reserved >= allowance.credits
    }

    func canAdmit(at date: Date) -> Bool {
        if let pausedUntil, pausedUntil > date {
            return false
        }

        return trialId == nil && !isSpent
    }

    /// When the scope resumes, if it is paused and that is known.
    func resumeDate(at date: Date) -> Date? {
        if let pausedUntil, pausedUntil > date {
            return pausedUntil
        }

        guard let allowance = policy.allowance, let usage, usage.spent >= allowance.credits else {
            return nil
        }

        return allowance.period.interval(containing: date).end
    }

    // MARK: - Events

    mutating func advance(to date: Date) {
        if let pausedUntil, pausedUntil <= date, trialDelay == nil {
            self.pausedUntil = nil
        }

        guard let allowance = policy.allowance else {
            return
        }

        let start = allowance.period.interval(containing: date).start

        if let usage, start > usage.periodStart {
            self.usage = Usage(periodStart: start)
        }
    }

    /// Reserves a credit. Returns the period it belongs to.
    mutating func admit(_ id: RequestId) -> Date? {
        if trialDelay != nil {
            trialId = id
        }

        usage?.reserved += 1
        return usage?.periodStart
    }

    /// Settles the credit reserved in the period starting at `periodStart`.
    mutating func settle(_ id: RequestId, periodStart: Date?, isSpent: Bool, isSuccess: Bool) {
        // Only the trial's success ends the pause; others were sent before it.
        if trialId == id {
            trialId = nil

            if isSuccess {
                trialDelay = nil
                pausedUntil = nil
            }
        }

        // A credit belongs to the period its request was sent in.
        guard let usage, usage.periodStart == periodStart else {
            return
        }

        self.usage?.reserved -= 1

        if isSpent {
            self.usage?.spent += 1
        }
    }

    mutating func recordExhaustion(until end: Date?, admittedAt: Time, now: Time, date: Date) {
        if let end {
            pausedAt = now
            pausedUntil = max(pausedUntil ?? end, end)
            trialDelay = nil
            return
        }

        // Replies to requests sent before the pause say nothing new.
        guard pausedUntil == nil || admittedAt >= pausedAt else {
            return
        }

        let delay = trialDelay.map { min($0 * 2, Tuning.lastTrial) } ?? Tuning.firstTrial
        pausedAt = now
        pausedUntil = date.addingTimeInterval(delay)
        trialDelay = delay
    }

    /// Replaces the count with the provider's. Ignored while a call is in flight.
    mutating func reconcile(spent: Int) -> Bool {
        guard usage?.reserved == 0 else {
            return false
        }

        usage?.spent = max(0, spent)
        return true
    }

    /// Credits still reserved when the app stopped count as spent.
    mutating func restore(usage: Usage?, pausedUntil: Date?, trialDelay: TimeInterval?) {
        self.pausedUntil = pausedUntil
        self.trialDelay = trialDelay

        guard let usage, self.usage?.periodStart == usage.periodStart else {
            return
        }

        self.usage?.spent = usage.spent + usage.reserved
    }
}
