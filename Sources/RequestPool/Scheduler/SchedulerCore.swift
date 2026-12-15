import Foundation

/// The scheduling rules, as a value driven by explicit times. No tasks, clocks or I/O, so every run repeats.
package struct SchedulerCore: Sendable {
    package struct Admission: Equatable, Sendable {
        package let cost: Double
        package let id: RequestId
        package let isExtraSlot: Bool
        package let queuedAt: Time
        package let request: ScheduledRequest
        package let time: Time

        package var wait: Duration {
            time - queuedAt
        }

        package init(
            cost: Double,
            id: RequestId,
            isExtraSlot: Bool,
            queuedAt: Time,
            request: ScheduledRequest,
            time: Time
        ) {
            self.cost = cost
            self.id = id
            self.isExtraSlot = isExtraSlot
            self.queuedAt = queuedAt
            self.request = request
            self.time = time
        }
    }

    package struct Failure: Equatable, Sendable {
        package let id: RequestId
        package let reason: WaitFailure
    }

    package struct Decisions: Equatable, Sendable {
        package var admitted: [Admission] = []
        package var failed: [Failure] = []
    }

    struct Active: Sendable {
        let admittedAt: Time
        /// Period each reserved credit belongs to.
        let periods: [ScopeId: Date]
        let request: ScheduledRequest
        var slot: EndpointState.Slot
    }

    /// Wall-clock date of time zero. The owner updates it when the system clock changes.
    package var epoch: Date
    /// Credit earned at the cap and therefore lost, for reporting.
    package internal(set) var lostCredit: [ScopeId: Double] = [:]

    var active: [RequestId: Active] = [:]
    var endpoints: [EndpointId: EndpointState] = [:]
    /// Free ordinary slots that wait for held requests whose budget is still refilling.
    var keptSlots: [EndpointId: Set<RequestId>] = [:]
    var now: Time = .zero
    var periods: [ScopeId: PeriodBudget] = [:]
    /// Saved state of scopes that aren't configured yet.
    var restored = SchedulerSnapshot()
    /// Rate scopes, least recently served first.
    var scopeOrder: [ScopeId] = []
    var scopes: [ScopeId: ScopeState] = [:]
    private var lastId: RequestId = 0

    package init(epoch: Date = Date(timeIntervalSince1970: 0)) {
        self.epoch = epoch
    }

    var date: Date {
        epoch.addingTimeInterval(now.inSeconds)
    }

    // MARK: - Configuration

    package mutating func configure(_ endpoint: EndpointId, _ policy: EndpointPolicy) {
        precondition(endpoints[endpoint] == nil, "An endpoint is configured once, before use")
        endpoints[endpoint] = EndpointState(policy: policy)
    }

    package mutating func configure(_ scope: ScopeId, _ policy: PeriodPolicy) {
        precondition(periods[scope] == nil, "A scope is configured once, before use")
        periods[scope] = PeriodBudget(policy: policy, date: date)
        restorePeriod(scope)
    }

    package mutating func configure(_ scope: ScopeId, _ policy: RatePolicy) {
        precondition(scopes[scope] == nil, "A scope is configured once, before use")
        scopes[scope] = ScopeState(budget: RateBudget(policy: policy, now: now))
        scopeOrder.append(scope)
        restorePause(scope)
    }

    // MARK: - Inspection

    package func budget(_ scope: ScopeId) -> RateBudget? {
        scopes[scope]?.budget
    }

    package func credit(_ scope: ScopeId) -> Double {
        scopes[scope]?.credit ?? 0
    }

    /// Whether a stream has delivered its first message and is still running.
    package func isOpenStream(_ id: RequestId) -> Bool {
        active[id]?.slot == .openStream
    }

    package func heldRequest(_ scope: ScopeId) -> RequestId? {
        scopes[scope]?.hold?.id
    }

    package func period(_ scope: ScopeId) -> PeriodBudget? {
        periods[scope]
    }

    package func slotsInUse(_ endpoint: EndpointId) -> (ordinary: Int, extra: Int) {
        (endpoints[endpoint]?.ordinaryInUse ?? 0, endpoints[endpoint]?.extraInUse ?? 0)
    }

    package var waitingCount: Int {
        scopes.values.reduce(0) { $0 + $1.waiting.count }
    }

    // MARK: - Events

    /// Queues a request. Call ``advance(to:)`` afterwards to learn what may start.
    package mutating func enqueue(
        _ request: ScheduledRequest,
        at time: Time,
        notBefore: Time = .zero,
        waitLimit: Duration? = nil
    ) -> Result<RequestId, WaitFailure> {
        move(to: time)
        prepare(request)

        let largestCost = scopes[request.rateScope]?.budget.policy.largestCost ?? 0

        guard request.cost <= largestCost else {
            return .failure(.tooLarge(largestCost: largestCost))
        }

        if request.kind == .stream, hasNoStreamPlace(request.endpoint) {
            return .failure(.streamLimit)
        }

        lastId += 1
        scopes[request.rateScope]?.enqueue(
            WaitingRequest(
                deadline: waitLimit.map { time + $0 },
                id: lastId,
                notBefore: notBefore,
                queuedAt: time,
                request: request
            )
        )

        return .success(lastId)
    }

    /// Removes a request that hasn't been admitted.
    ///
    /// - Returns: `false` if it isn't waiting.
    @discardableResult
    package mutating func cancel(_ id: RequestId, at time: Time) -> Bool {
        move(to: time)

        for scope in scopeOrder {
            if let waiting = scopes[scope]?.waiting.first(where: { $0.id == id }) {
                scopes[scope]?.remove(waiting)
                return true
            }
        }

        return false
    }

    /// Settles an admitted request and frees its slot.
    package mutating func finish(_ id: RequestId, _ outcome: AttemptOutcome, at time: Time) {
        move(to: time)

        guard let active = active.removeValue(forKey: id) else {
            return
        }

        let request = active.request
        endpoints[request.endpoint]?.release(active.slot)
        let (now, date) = (now, date)

        for scope in request.periodScopes {
            let probe = probeResult(of: outcome, in: scope)
            periods[scope]?.settle(
                id,
                periodStart: active.periods[scope],
                isSpent: outcome == .success || outcome == .lost,
                probe: probe,
                now: now,
                date: date
            )
        }

        // A stream already counted as a success when it opened; what it reports later is current.
        let isOpenStream = active.slot == .openStream
        let admittedAt = isOpenStream ? now : active.admittedAt

        switch outcome {
        case .failed, .lost, .unavailable, .unreachable:
            return
        case let .quota(signal):
            recordQuota(signal, request: request, admittedAt: admittedAt)
        case .success:
            guard !isOpenStream else {
                return
            }

            scopes[request.rateScope]?.budget.recordSuccess(cost: request.cost, admittedAt: admittedAt, now: now)
        }
    }

    /// Marks a stream's first message: it leaves the opening limit, counts as open, and ends a pause it probed.
    package mutating func streamOpened(_ id: RequestId, at time: Time) {
        move(to: time)

        guard let stream = active[id], stream.slot == .opening else {
            return
        }

        let request = stream.request
        active[id]?.slot = .openStream
        endpoints[request.endpoint]?.release(.opening)
        endpoints[request.endpoint]?.take(.openStream)
        request.periodScopes.forEach { periods[$0]?.passProbe(id) }
        scopes[request.rateScope]?.budget.recordSuccess(
            cost: request.cost,
            admittedAt: stream.admittedAt,
            now: now
        )
    }

    /// Takes back an admission whose request was never sent.
    package mutating func withdraw(_ id: RequestId, at time: Time) {
        move(to: time)

        guard let active = active.removeValue(forKey: id) else {
            return
        }

        endpoints[active.request.endpoint]?.release(active.slot)
        scopes[active.request.rateScope]?.budget.refund(active.request.cost)
        let (now, date) = (now, date)

        for scope in active.request.periodScopes {
            periods[scope]?.settle(
                id,
                periodStart: active.periods[scope],
                isSpent: false,
                probe: .notSent,
                now: now,
                date: date
            )
        }
    }

    /// Replaces an allowance's count with the provider's. Ignored while a call is in flight.
    @discardableResult
    package mutating func reconcile(_ scope: ScopeId, spent: Int, at time: Time) -> Bool {
        move(to: time)
        return periods[scope]?.reconcile(spent: spent) ?? false
    }

    /// Admits everything that may start now and drops requests that have waited too long.
    package mutating func advance(to time: Time) -> Decisions {
        move(to: time)
        var decisions = Decisions()
        dropExpired(&decisions, isOverdueOnly: true)

        repeat {
            while let admission = admitNext() {
                decisions.admitted.append(admission)
            }
        } while dropExpired(&decisions, isOverdueOnly: false)

        noteWhatBlocks()
        return decisions
    }

    /// The next time ``advance(to:)`` could change something without another event.
    package func nextWake() -> Time? {
        var wake: Time?

        func consider(_ time: Time?) {
            if let time, time > now {
                wake = min(wake ?? time, time)
            }
        }

        for state in scopes.values where state.hasWaiting {
            consider(state.budget.pausedUntil)
            consider(state.budget.stepDue)
            let reserve = reserve(in: state)

            for waiting in state.waiting {
                consider(waiting.deadline)
                consider(waiting.notBefore)

                for scope in waiting.request.periodScopes {
                    consider(periods[scope]?.resumeDate(at: date).map(time(of:)))
                }

                if !state.budget.isPaused(at: now) {
                    let needed = waiting.request.cost + reserve.cost(ahead: waiting)
                    consider(state.budget.wait(for: needed).map { now + $0 })
                }
            }
        }

        return wake
    }
}

// MARK: - Events, private

private extension SchedulerCore {
    /// Drops requests past their deadline, or also those that reached it just now or face too long a pause.
    ///
    /// Overdue ones go before anything is admitted; the rest only if they can't start at this very moment, so a
    /// wait limit of zero still allows one attempt.
    @discardableResult
    mutating func dropExpired(_ decisions: inout Decisions, isOverdueOnly: Bool) -> Bool {
        var dropped = false

        for scope in scopeOrder {
            let expired = scopes[scope]?.waiting.filter { waiting in
                let isExpired = waiting.deadline.map { isOverdueOnly ? $0 < now : $0 <= now } ?? false
                return isExpired || !isOverdueOnly && isPausedTooLong(waiting)
            } ?? []

            for waiting in expired.sorted(by: { $0.id < $1.id }) {
                decisions.failed.append(Failure(id: waiting.id, reason: expiryReason(waiting)))
                scopes[scope]?.remove(waiting)
                dropped = true
            }
        }

        return dropped
    }

    func expiryReason(_ waiting: WaitingRequest) -> WaitFailure {
        let request = waiting.request

        for scope in request.periodScopes {
            if let period = periods[scope], !period.canAdmit(at: date) {
                return .paused(scope, resumesAt: period.resumeDate(at: date))
            }
        }

        if let budget = scopes[request.rateScope]?.budget, budget.isPaused(at: now) {
            return .paused(request.rateScope, resumesAt: date(of: budget.pausedUntil))
        }

        return .queueTimeout
    }

    func isPausedTooLong(_ waiting: WaitingRequest) -> Bool {
        guard let limit = waiting.request.pauseLimit,
              case let .paused(_, resumesAt) = expiryReason(waiting) else {
            return false
        }

        return resumesAt.map { $0 > date.addingTimeInterval(limit.inSeconds) } ?? true
    }

    func hasNoStreamPlace(_ endpoint: EndpointId) -> Bool {
        guard let state = endpoints[endpoint] else {
            return true
        }

        let queued = scopes.values
            .flatMap(\.waiting)
            .filter { $0.request.kind == .stream && $0.request.endpoint == endpoint }
            .count
        return state.openStreams + state.openingStreams + queued >= state.policy.openStreams
    }

    /// Creates default policies for scopes and endpoints that weren't configured.
    mutating func prepare(_ request: ScheduledRequest) {
        if endpoints[request.endpoint] == nil {
            configure(request.endpoint, EndpointPolicy())
        }

        if scopes[request.rateScope] == nil {
            configure(request.rateScope, .adaptive())
        }

        for scope in request.periodScopes where periods[scope] == nil {
            configure(scope, PeriodPolicy())
        }
    }

    /// What an attempt says about a pause that `scope` was probing.
    func probeResult(of outcome: AttemptOutcome, in scope: ScopeId) -> PeriodBudget.ProbeResult {
        switch outcome {
        case .success: .passed
        case let .quota(signal) where signal.window == .period && signal.scope == scope: .refused
        case .failed, .lost, .quota, .unavailable: .inconclusive
        case .unreachable: .notSent
        }
    }

    mutating func recordQuota(_ signal: QuotaSignal, request: ScheduledRequest, admittedAt: Time) {
        switch signal.window {
        case .period:
            let end: Date? = switch signal.end {
            case let .after(duration): date.addingTimeInterval(duration.inSeconds)
            case let .at(date): date
            case .unknown: nil
            }

            if periods[signal.scope] == nil {
                configure(signal.scope, PeriodPolicy())
            }

            let (now, date) = (now, date)
            periods[signal.scope]?.recordExhaustion(until: end, admittedAt: admittedAt, now: now, date: date)

        case .rate:
            let delay: Duration? = switch signal.end {
            case let .after(duration): duration
            case let .at(end): .roundedUp(seconds: max(0, end.timeIntervalSince(date)))
            case .unknown: nil
            }

            scopes[signal.scope]?.budget.recordQuotaError(
                retryAfter: delay,
                allowedRate: signal.allowedRate,
                admittedAt: admittedAt,
                now: now
            )
        }
    }
}

extension SchedulerCore {
    mutating func move(to time: Time) {
        precondition(time >= now, "Time can't go back")
        now = time

        for scope in scopeOrder {
            scopes[scope]?.budget.advance(to: now)
        }

        let date = date

        for scope in periods.keys {
            periods[scope]?.advance(to: date)
        }
    }

    func date(of time: Time) -> Date {
        epoch.addingTimeInterval(time.inSeconds)
    }

    func time(of date: Date) -> Time {
        // Dates are only precise to about a microsecond; a wake must not land just before one.
        .roundedUp(seconds: max(0, date.timeIntervalSince(epoch) + 0.001))
    }
}
