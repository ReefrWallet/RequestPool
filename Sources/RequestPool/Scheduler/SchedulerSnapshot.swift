import Foundation

/// What must survive a relaunch: long pauses and allowance counts.
package struct SchedulerSnapshot: Codable, Equatable, Sendable {
    struct Period: Codable, Equatable, Sendable {
        var pausedUntil: Date?
        var trialDelay: TimeInterval?
        var usage: PeriodBudget.Usage?

        func isRelevant(at date: Date) -> Bool {
            trialDelay != nil || usage != nil || pausedUntil.map { $0 > date } == true
        }
    }

    /// Shorter pauses aren't worth saving.
    static let minimumPause = Duration.seconds(60)

    var periods: [ScopeId: Period] = [:]
    var ratePauses: [ScopeId: Date] = [:]

    package init() {}
}

/// Keeps the last snapshot. `save` returns only once it is stored, since a credit must be recorded before its
/// request is sent.
package protocol SchedulerStore: Sendable {
    func load() -> SchedulerSnapshot?
    func save(_ snapshot: SchedulerSnapshot)
}

package extension SchedulerCore {
    var snapshot: SchedulerSnapshot {
        // Scopes not configured since launch keep what was saved for them.
        var snapshot = SchedulerSnapshot()
        snapshot.periods = restored.periods.filter { $0.value.isRelevant(at: date) }
        snapshot.ratePauses = restored.ratePauses.filter { $0.value > date }

        for (scope, period) in periods {
            let entry = SchedulerSnapshot.Period(
                pausedUntil: period.pausedUntil,
                trialDelay: period.trialDelay,
                usage: period.usage
            )

            if entry != SchedulerSnapshot.Period() {
                snapshot.periods[scope] = entry
            }
        }

        for (scope, state) in scopes where state.budget.pausedUntil - now > SchedulerSnapshot.minimumPause {
            snapshot.ratePauses[scope] = date(of: state.budget.pausedUntil)
        }

        return snapshot
    }

    /// Applies a snapshot to the scopes already configured and to those configured later.
    mutating func restore(_ snapshot: SchedulerSnapshot) {
        restored = snapshot
        periods.keys.forEach { restorePeriod($0) }
        scopes.keys.forEach { restorePause($0) }
    }
}

extension SchedulerCore {
    mutating func restorePause(_ scope: ScopeId) {
        if let end = restored.ratePauses.removeValue(forKey: scope), end > date {
            let time = time(of: end)
            scopes[scope]?.budget.restorePause(until: time, now: now)
        }
    }

    mutating func restorePeriod(_ scope: ScopeId) {
        if let period = restored.periods.removeValue(forKey: scope) {
            periods[scope]?.restore(
                usage: period.usage,
                pausedUntil: period.pausedUntil,
                trialDelay: period.trialDelay
            )
        }
    }
}
