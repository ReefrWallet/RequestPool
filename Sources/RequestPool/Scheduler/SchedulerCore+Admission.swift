import Foundation

/// Budget of one scope that is spoken for.
struct Reserve {
    let held: ScopeState.Hold?
    /// Cost of the next critical request, which weighted work leaves untouched.
    let critical: Double

    func cost(ahead waiting: WaitingRequest) -> Double {
        guard held?.id != waiting.id else {
            return 0
        }

        return (held?.cost ?? 0) + (waiting.request.priority.isCritical ? 0 : critical)
    }
}

/// Who goes next: due turns, then critical work, then weighted work.
extension SchedulerCore {
    private enum Turn {
        case hold(ScopeId)
        case slot(EndpointId)
    }

    /// Admits one request, or returns `nil` if none may start now.
    mutating func admitNext() -> Admission? {
        refreshTurns()
        // Ordinary slots kept free for held requests whose budget is still refilling.
        var kept: [EndpointId: Int] = [:]

        for turn in dueTurns() {
            switch turn {
            case let .hold(scope):
                guard let held = held(in: scope) else {
                    continue
                }

                let hasSlot = hasOrdinarySlot(held.request, kept: kept)

                if hasSlot, scopes[scope]?.budget.canAfford(held.request.cost) == true {
                    return admit(held)
                }

                if hasSlot, held.request.kind == .unary {
                    kept[held.request.endpoint, default: 0] += 1
                }

            case let .slot(endpoint):
                if let waiting = slotTurnCandidate(endpoint, kept: kept) {
                    endpoints[endpoint]?.clearTurn()
                    return admit(waiting)
                }
            }
        }

        return nextCritical(kept: kept).map { admit($0, isExtraSlotAllowed: true, kept: kept) }
            ?? nextWeighted(kept: kept).map { admit($0) }
    }

    /// Cost set aside in the scope before `waiting` may spend anything.
    func reserved(ahead waiting: WaitingRequest, in state: ScopeState) -> Double {
        reserve(in: state).cost(ahead: waiting)
    }

    func reserve(in state: ScopeState) -> Reserve {
        Reserve(held: state.hold, critical: criticalCost(in: state))
    }

    private func criticalCost(in state: ScopeState) -> Double {
        state.firstCritical(where: isEligible)?.request.cost ?? 0
    }

    /// Records why eligible requests are still waiting, as evidence for recovery steps.
    mutating func noteWhatBlocks() {
        for scope in scopeOrder {
            guard let state = scopes[scope] else {
                continue
            }

            let reserve = reserve(in: state)
            var slotBlockedCost: Double?

            for waiting in state.waiting where isEligible(waiting) {
                if !hasSlot(waiting.request) {
                    slotBlockedCost = min(slotBlockedCost ?? .infinity, waiting.request.cost)
                } else if !state.budget.canAfford(waiting.request.cost + reserve.cost(ahead: waiting)) {
                    scopes[scope]?.budget.noteRateHeld()
                }
            }

            scopes[scope]?.budget.slotBlockedCost = slotBlockedCost
        }
    }
}

private extension SchedulerCore {
    // MARK: - Eligibility

    func canSpend(_ waiting: WaitingRequest) -> Bool {
        guard let state = scopes[waiting.request.rateScope] else {
            return false
        }

        return state.budget.canAfford(waiting.request.cost + reserved(ahead: waiting, in: state))
    }

    func hasOrdinarySlot(_ request: ScheduledRequest, kept: [EndpointId: Int] = [:]) -> Bool {
        guard let endpoint = endpoints[request.endpoint] else {
            return false
        }

        return switch request.kind {
        case .stream: endpoint.freeOpening > 0
        case .unary: endpoint.freeOrdinary > kept[request.endpoint, default: 0]
        }
    }

    func hasSlot(_ request: ScheduledRequest, kept: [EndpointId: Int] = [:]) -> Bool {
        hasOrdinarySlot(request, kept: kept)
            || request.priority.isCritical && request.kind == .unary
            && (endpoints[request.endpoint]?.freeExtra ?? 0) > 0
    }

    /// Whether nothing but budget, slots and turns holds the request back.
    func isEligible(_ waiting: WaitingRequest) -> Bool {
        waiting.notBefore <= now
            && scopes[waiting.request.rateScope]?.budget.isPaused(at: now) == false
            && waiting.request.periodScopes.allSatisfy { periods[$0]?.canAdmit(at: date) ?? true }
    }

    // MARK: - Turns

    /// Drops credit and turns nobody can use, and holds the next request once the credit covers it.
    mutating func refreshTurns() {
        for scope in scopeOrder {
            guard let state = scopes[scope], state.credit > 0 || state.hold != nil else {
                continue
            }

            guard let next = state.nextWeighted(where: isEligible) else {
                scopes[scope]?.credit = 0
                scopes[scope]?.hold = nil
                continue
            }

            if let held = held(in: scope), isEligible(held) {
                continue
            }

            scopes[scope]?.hold = state.credit >= next.request.cost
                ? ScopeState.Hold(cost: next.request.cost, id: next.id, since: now)
                : nil
        }

        for (endpoint, state) in endpoints where state.slotCredit > 0 {
            if !hasWeightedWork(on: endpoint, outside: state.turnEarner) {
                endpoints[endpoint]?.clearTurn()
            }
        }
    }

    /// Oldest first.
    private func dueTurns() -> [Turn] {
        let holds = scopes.compactMap { scope, state in
            state.hold.map { (since: $0.since, key: scope.value, turn: Turn.hold(scope)) }
        }

        let slots = endpoints.compactMap { endpoint, state in
            state.turnSince.map { (since: $0, key: endpoint.value, turn: Turn.slot(endpoint)) }
        }

        return (holds + slots).sorted { ($0.since, $0.key) < ($1.since, $1.key) }.map(\.turn)
    }

    func hasWeightedWork(on endpoint: EndpointId, outside earner: ScopeId?, isAffordable: Bool = false) -> Bool {
        scopeOrder.contains { scope in
            scope != earner && scopes[scope]?.nextWeighted {
                isUnary($0, on: endpoint) && (!isAffordable || canSpend($0))
            } != nil
        }
    }

    func held(in scope: ScopeId) -> WaitingRequest? {
        guard let hold = scopes[scope]?.hold else {
            return nil
        }

        return scopes[scope]?.nextWeighted { $0.id == hold.id }
    }

    func isUnary(_ waiting: WaitingRequest, on endpoint: EndpointId) -> Bool {
        waiting.request.endpoint == endpoint && waiting.request.kind == .unary && isEligible(waiting)
    }

    func slotTurnCandidate(_ endpoint: EndpointId, kept: [EndpointId: Int]) -> WaitingRequest? {
        for scope in scopeOrder where scope != endpoints[endpoint]?.turnEarner {
            let next = scopes[scope]?.nextWeighted { isUnary($0, on: endpoint) }

            if let next, hasOrdinarySlot(next.request, kept: kept), canSpend(next) {
                return next
            }
        }

        return nil
    }

    // MARK: - Selection

    /// The longest-waiting critical request that may start. One short of budget isn't overtaken in its scope.
    func nextCritical(kept: [EndpointId: Int]) -> WaitingRequest? {
        scopeOrder
            .compactMap { scope -> WaitingRequest? in
                guard let state = scopes[scope], !isCriticalStopped(state) else {
                    return nil
                }

                let next = state.firstCritical { isEligible($0) && hasSlot($0.request, kept: kept) }
                return next.flatMap { canSpend($0) ? $0 : nil }
            }
            .min { $0.id < $1.id }
    }

    func isCriticalStopped(_ state: ScopeState) -> Bool {
        creditCapRule == .limitCritical
            && state.hold != nil
            && state.credit >= state.budget.policy.largestCost
    }

    func nextWeighted(kept: [EndpointId: Int]) -> WaitingRequest? {
        for scope in scopeOrder {
            let next = scopes[scope]?.nextWeighted { isEligible($0) && hasOrdinarySlot($0.request, kept: kept) }

            if let next, canSpend(next) {
                return next
            }
        }

        return nil
    }

    // MARK: - Admission

    mutating func admit(
        _ waiting: WaitingRequest,
        isExtraSlotAllowed: Bool = false,
        kept: [EndpointId: Int] = [:]
    ) -> Admission {
        let request = waiting.request
        let slot: EndpointState.Slot = switch request.kind {
        case .stream: .opening
        case .unary: isExtraSlotAllowed && !hasOrdinarySlot(request, kept: kept) ? .extra : .ordinary
        }

        scopes[request.rateScope]?.serve(waiting)
        scopes[request.rateScope]?.budget.admit(cost: request.cost, at: now)
        endpoints[request.endpoint]?.take(slot)

        if request.priority.isCritical {
            earnCredit(request)

            if slot == .ordinary {
                earnSlotCredit(request)
            }
        } else {
            scopeOrder.removeAll { $0 == request.rateScope }
            scopeOrder.append(request.rateScope)
        }

        var reservedPeriods: [ScopeId: Date] = [:]

        for scope in request.periodScopes {
            reservedPeriods[scope] = periods[scope]?.admit(waiting.id)
        }

        active[waiting.id] = Active(admittedAt: now, periods: reservedPeriods, request: request, slot: slot)
        return Admission(
            cost: request.cost,
            id: waiting.id,
            isExtraSlot: slot == .extra,
            queuedAt: waiting.queuedAt,
            request: request,
            time: now
        )
    }

    /// Critical cost earns the scope's weighted work a quarter as much, so a fifth of the total.
    ///
    /// The cap applies once a request is held. Before that the last step may overshoot it by a quarter of one
    /// request; dropping that would cost the weighted share even when nothing waits for a slot.
    mutating func earnCredit(_ request: ScheduledRequest) {
        guard let state = scopes[request.rateScope], state.nextWeighted(where: isEligible) != nil else {
            return
        }

        let earned = state.credit + request.cost / 4
        let cap = state.hold == nil ? earned : max(state.credit, state.budget.policy.largestCost)
        scopes[request.rateScope]?.credit = min(cap, earned)
        lostCredit[request.rateScope, default: 0] += max(0, earned - cap)
    }

    /// Counted in slots, so scopes with different units never mix.
    mutating func earnSlotCredit(_ request: ScheduledRequest) {
        guard
            hasWeightedWork(on: request.endpoint, outside: request.rateScope, isAffordable: true),
            let credit = endpoints[request.endpoint]?.slotCredit
        else {
            return
        }

        endpoints[request.endpoint]?.turnEarner = request.rateScope
        endpoints[request.endpoint]?.slotCredit = min(EndpointState.slotsPerTurn, credit + 1)

        if credit + 1 == EndpointState.slotsPerTurn {
            endpoints[request.endpoint]?.turnSince = now
        }
    }
}
