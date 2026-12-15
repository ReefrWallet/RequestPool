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
        keptSlots = [:]

        for turn in dueTurns() {
            switch turn {
            case let .hold(scope):
                guard let held = held(in: scope), hasOrdinarySlot(held) else {
                    continue
                }

                if scopes[scope]?.budget.canAfford(held.request.cost) == true {
                    return admit(held)
                }

                if held.request.kind == .unary {
                    keptSlots[held.request.endpoint, default: []].insert(held.id)
                }

            case let .slot(endpoint):
                if let waiting = slotTurnCandidate(endpoint) {
                    endpoints[endpoint]?.clearTurn()
                    return admit(waiting)
                }
            }
        }

        return (nextCritical() ?? nextWeighted()).map { admit($0) }
    }

    /// Cost set aside in the scope before `waiting` may spend anything.
    func reserved(ahead waiting: WaitingRequest, in state: ScopeState) -> Double {
        reserve(in: state).cost(ahead: waiting)
    }

    /// Only requests with a slot to use count: the budget of one that can't start anyway would lie idle.
    func reserve(in state: ScopeState) -> Reserve {
        let held = state.hold.flatMap { hold in state.nextWeighted { $0.id == hold.id } }

        return Reserve(
            held: held.map { hasOrdinarySlot($0) } == true ? state.hold : nil,
            critical: state.firstCritical { isEligible($0) && hasSlot($0) }?.request.cost ?? 0
        )
    }

    /// Records why eligible requests are still waiting, as evidence for recovery steps.
    mutating func noteWhatBlocks() {
        for scope in scopeOrder {
            guard let state = scopes[scope] else {
                continue
            }

            let reserve = reserve(in: state)
            var largestWaitingCost: Double?
            var slotBlockedCost: Double?

            for waiting in state.waiting where isEligible(waiting) {
                if !hasSlot(waiting) {
                    slotBlockedCost = min(slotBlockedCost ?? .infinity, waiting.request.cost)
                } else if !state.budget.canAfford(waiting.request.cost + reserve.cost(ahead: waiting)) {
                    largestWaitingCost = max(largestWaitingCost ?? 0, waiting.request.cost)
                    scopes[scope]?.budget.noteRateHeld()
                }
            }

            scopes[scope]?.budget.largestWaitingCost = largestWaitingCost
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

    /// Whether a slot for any priority is free and not kept for another request.
    func hasOrdinarySlot(_ waiting: WaitingRequest) -> Bool {
        let request = waiting.request

        guard let endpoint = endpoints[request.endpoint] else {
            return false
        }

        return switch request.kind {
        case .stream: endpoint.freeOpening > 0
        case .unary: endpoint.freeOrdinary > (keptSlots[request.endpoint]?.count { $0 != waiting.id } ?? 0)
        }
    }

    func hasSlot(_ waiting: WaitingRequest) -> Bool {
        let request = waiting.request
        return hasOrdinarySlot(waiting)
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

    func slotTurnCandidate(_ endpoint: EndpointId) -> WaitingRequest? {
        for scope in scopeOrder where scope != endpoints[endpoint]?.turnEarner {
            let next = scopes[scope]?.nextWeighted { isUnary($0, on: endpoint) }

            if let next, hasOrdinarySlot(next), canSpend(next) {
                return next
            }
        }

        return nil
    }

    // MARK: - Selection

    /// The longest-waiting critical request that may start. One short of budget isn't overtaken in its scope.
    func nextCritical() -> WaitingRequest? {
        scopeOrder
            .compactMap { scope -> WaitingRequest? in
                guard let state = scopes[scope] else {
                    return nil
                }

                let next = state.firstCritical { isEligible($0) && hasSlot($0) }
                return next.flatMap { canSpend($0) ? $0 : nil }
            }
            .min { $0.id < $1.id }
    }

    func nextWeighted() -> WaitingRequest? {
        for scope in scopeOrder {
            let next = scopes[scope]?.nextWeighted { isEligible($0) && hasOrdinarySlot($0) }

            if let next, canSpend(next) {
                return next
            }
        }

        return nil
    }

    // MARK: - Admission

    mutating func admit(_ waiting: WaitingRequest) -> Admission {
        let request = waiting.request
        let slot: EndpointState.Slot = switch request.kind {
        case .stream: .opening
        case .unary: hasOrdinarySlot(waiting) ? .ordinary : .extra
        }

        scopes[request.rateScope]?.serve(waiting)
        scopes[request.rateScope]?.budget.admit(cost: request.cost)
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
    /// The cap applies once a request is held, so credit is lost while that request waits for a slot. Before that the last step may overshoot it by a quarter of one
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
