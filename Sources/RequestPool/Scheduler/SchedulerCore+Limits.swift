import Foundation

extension SchedulerCore {
    // MARK: - Configuration on first use

    mutating func configureIfNeeded(_ endpoint: RequestEndpoint, at time: Time) {
        move(to: time)

        if endpoints[endpoint.id] == nil {
            configure(endpoint.id, endpoint.policy)
        }

        if scopes[endpoint.rateScope.id] == nil {
            configure(endpoint.rateScope.id, endpoint.rateScope.policy)
        }

        endpoint.periodScopes.forEach { configureIfNeeded($0, at: time) }
    }

    mutating func configureIfNeeded(_ scope: PeriodScope, at time: Time) {
        move(to: time)

        if periods[scope.id] == nil {
            configure(scope.id, scope.policy)
        }
    }

    // MARK: - Reporting

    /// Every scope that is paused or runs below its normal rate. Pauses win when a scope has both.
    var limits: [ScopeId: ScopeLimit] {
        var limits: [ScopeId: ScopeLimit] = [:]

        for (scope, state) in scopes {
            let budget = state.budget

            if budget.isPaused(at: now) {
                limits[scope] = .paused(resumesAt: date(of: budget.pausedUntil))
            } else if budget.isThrottled {
                limits[scope] = .slowed(share: budget.policy.limit.flatMap { limit in
                    budget.rate.map { $0 / limit.perSecond }
                })
            }
        }

        for (scope, period) in periods {
            if let end = period.resumeDate(at: date) {
                limits[scope] = .paused(resumesAt: max(end, limits[scope]?.resumesAt ?? end))
            } else if period.trialDelay != nil, limits[scope]?.resumesAt == nil {
                limits[scope] = .paused(resumesAt: nil)
            }
        }

        return limits
    }

    /// When the next pause ends, whether or not anything waits for it.
    func nextResume() -> Time? {
        let rates = scopes.values.map(\.budget.pausedUntil)
        let resets = periods.values.compactMap { $0.resumeDate(at: date).map(time(of:)) }
        return (rates + resets).filter { $0 > now }.min()
    }

    func usage(of scope: ScopeId) -> AllowanceUsage? {
        guard let period = periods[scope], let allowance = period.policy.allowance, let usage = period.usage else {
            return nil
        }

        return AllowanceUsage(
            credits: allowance.credits,
            renewsAt: allowance.period.interval(containing: date).end,
            used: usage.spent + usage.reserved
        )
    }
}
