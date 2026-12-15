import Foundation

/// What one attempt produced.
package struct Attempt<Value: Sendable>: Sendable {
    /// Whether it must not be sent again, whatever the replay policy says.
    package var isFinal = false
    /// Whether a quota refusal came inside a reply rather than as HTTP 429.
    package var isInBand = false
    package let outcome: AttemptOutcome
    package let result: Result<Value, any Error>

    package init(
        _ outcome: AttemptOutcome,
        _ result: Result<Value, any Error>,
        isFinal: Bool = false,
        isInBand: Bool = false
    ) {
        self.isFinal = isFinal
        self.isInBand = isInBand
        self.outcome = outcome
        self.result = result
    }
}

/// Where a request is, for status reporting.
package enum RequestPhase: Equatable, Sendable {
    case queued
    case running
    /// One attempt ended. Another ``queued`` may follow.
    case settled(AttemptOutcome)
    /// Left the queue without being sent.
    case withdrawn
}

/// Runs requests when ``SchedulerCore`` admits them. Adds the clock, waiting callers and cancellation.
package actor RequestScheduler<C: Clock> where C.Duration == Duration {
    private struct Waiter {
        let continuation: CheckedContinuation<Void, any Error>
        let ticket: DispatchTicket
    }

    private let clock: C
    private var core: SchedulerCore
    private let date: @Sendable () -> Date
    private var limits: [ScopeId: ScopeLimit] = [:]
    /// Called when a scope is paused, slowed or restored.
    private let onLimits: (@Sendable ([ScopeId: ScopeLimit]) -> Void)?
    private var savedSnapshot: SchedulerSnapshot
    private let start: C.Instant
    private let store: (any SchedulerStore)?
    private var waiters: [RequestId: Waiter] = [:]
    private var wakeTask: Task<Void, Never>?
    /// Runs between admission and dispatch, so tests can force either order of a race.
    private let willDispatch: (@Sendable () async -> Void)?

    package init(
        clock: C,
        store: (any SchedulerStore)? = nil,
        date: @escaping @Sendable () -> Date = { Date() },
        onLimits: (@Sendable ([ScopeId: ScopeLimit]) -> Void)? = nil,
        willDispatch: (@Sendable () async -> Void)? = nil
    ) {
        self.clock = clock
        self.date = date
        self.onLimits = onLimits
        self.store = store
        self.willDispatch = willDispatch
        start = clock.now
        core = SchedulerCore(epoch: date())

        if let snapshot = store?.load() {
            core.restore(snapshot)
        }

        savedSnapshot = core.snapshot
    }

    deinit {
        wakeTask?.cancel()
    }

    /// The scheduling state, for inspection.
    package var state: SchedulerCore {
        core
    }

    package func configure(_ endpoint: EndpointId, _ policy: EndpointPolicy) {
        core.configure(endpoint, policy)
    }

    package func configure(_ scope: ScopeId, _ policy: PeriodPolicy) {
        core.configure(scope, policy)
    }

    package func configure(_ scope: ScopeId, _ policy: RatePolicy) {
        core.configure(scope, policy)
    }

    /// Applies an endpoint's policies to whatever isn't configured yet. The first policy of a scope stays.
    package func register(_ endpoint: RequestEndpoint) {
        core.configureIfNeeded(endpoint, at: synchronize())
    }

    package func usage(of scope: PeriodScope) -> AllowanceUsage? {
        core.configureIfNeeded(scope, at: synchronize())
        return core.usage(of: scope.id)
    }

    @discardableResult
    package func reconcile(_ scope: ScopeId, spent: Int) -> Bool {
        let isApplied = core.reconcile(scope, spent: spent, at: synchronize())
        update()
        return isApplied
    }

    /// Waits for admission and runs `operation`, again if `replay` allows it.
    ///
    /// `waitLimit` bounds the total time spent waiting, not the pause itself. Throws ``RequestPoolError`` if
    /// the wait fails; otherwise returns or throws what the last attempt produced.
    package func perform<Value: Sendable>(
        _ request: ScheduledRequest,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        onPhase: (@Sendable (RequestPhase) -> Void)? = nil,
        operation: @Sendable () async -> Attempt<Value>
    ) async throws -> Value {
        try await run(request, replay: replay, waitLimit: waitLimit, onPhase: onPhase) { _ in await operation() }
    }

    /// Like ``perform(_:replay:waitLimit:onPhase:operation:)``, for a stream that lasts as long as `operation`.
    ///
    /// `operation` awaits the closure it is given at its first message. From then on it is never sent again.
    package func performStream<Value: Sendable>(
        _ request: ScheduledRequest,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        onPhase: (@Sendable (RequestPhase) -> Void)? = nil,
        operation: @Sendable (_ opened: @escaping @Sendable () async -> Void) async -> Attempt<Value>
    ) async throws -> Value {
        precondition(request.kind == .stream)

        return try await run(request, replay: replay, waitLimit: waitLimit, onPhase: onPhase) { id in
            var attempt = await operation { [weak self] in
                await self?.streamOpened(id)
            }

            if await self.state.isOpenStream(id) {
                attempt.isFinal = true
            }

            return attempt
        }
    }

    // MARK: - Private

    private var now: Time {
        start.duration(to: clock.now)
    }

    private func streamOpened(_ id: RequestId) {
        core.streamOpened(id, at: synchronize())
        update()
    }

    private func run<Value: Sendable>(
        _ request: ScheduledRequest,
        replay: ReplayPolicy,
        waitLimit: Duration,
        onPhase: (@Sendable (RequestPhase) -> Void)?,
        operation: @Sendable (RequestId) async -> Attempt<Value>
    ) async throws -> Value {
        let ticket = DispatchTicket()

        return try await withTaskCancellationHandler {
            var notBefore = Time.zero
            var remaining = waitLimit
            var retry = 0

            while true {
                let waitStart = now
                onPhase?(.queued)
                let id: RequestId

                do {
                    id = try await admission(of: request, ticket: ticket, notBefore: notBefore, waitLimit: remaining)
                } catch {
                    onPhase?(.withdrawn)
                    throw error
                }

                remaining = max(.zero, remaining - (now - waitStart))
                await willDispatch?()

                guard ticket.claimDispatch() else {
                    core.withdraw(id, at: synchronize())
                    update()
                    onPhase?(.withdrawn)
                    throw failure(.cancelled, ticket: ticket)
                }

                onPhase?(.running)
                let attempt = await operation(id)
                core.finish(id, attempt.outcome, at: synchronize())
                update()
                onPhase?(.settled(attempt.outcome))

                guard !attempt.isFinal,
                      replay.allows(attempt.outcome, isInBand: attempt.isInBand, retry: retry) else {
                    return try attempt.result.get()
                }

                if case let .unavailable(retryAfter) = attempt.outcome {
                    notBefore = now + (retryAfter ?? .seconds(1 << min(retry, 6)))
                }

                retry += 1
            }
        } onCancel: {
            ticket.cancel()
            Task { await self.dropCancelled() }
        }
    }

    private func admission(
        of request: ScheduledRequest,
        ticket: DispatchTicket,
        notBefore: Time,
        waitLimit: Duration
    ) async throws -> RequestId {
        let time = synchronize()
        let id: RequestId

        switch core.enqueue(request, at: time, notBefore: notBefore, waitLimit: waitLimit) {
        case let .failure(reason): throw failure(reason, ticket: ticket)
        case let .success(newId): id = newId
        }

        try await withCheckedThrowingContinuation { continuation in
            waiters[id] = Waiter(continuation: continuation, ticket: ticket)

            // Covers a cancellation that came before the waiter was stored.
            if ticket.isCancelled {
                dropCancelled()
            } else {
                // At the time it was queued, or a wait limit of zero would already have passed.
                update(at: time)
            }
        }

        return id
    }

    private func dropCancelled() {
        let time = synchronize()

        for (id, waiter) in waiters where waiter.ticket.isCancelled {
            core.cancel(id, at: time)
            resume(id, throwing: .cancelled)
        }

        update()
    }

    private func failure(_ reason: WaitFailure, ticket: DispatchTicket) -> RequestPoolError {
        ticket.wasDispatched ? .interrupted(reason) : .notSent(reason)
    }

    private func resume(_ id: RequestId, throwing reason: WaitFailure? = nil) {
        guard let waiter = waiters.removeValue(forKey: id) else {
            return
        }

        if let reason {
            waiter.continuation.resume(throwing: failure(reason, ticket: waiter.ticket))
        } else {
            waiter.continuation.resume()
        }
    }

    /// Follows changes of the system clock, ignoring jitter, and returns the current time.
    private func synchronize() -> Time {
        let now = now
        let epoch = date().addingTimeInterval(-now.inSeconds)

        if abs(epoch.timeIntervalSince(core.epoch)) > 1 {
            core.epoch = epoch
        }

        return now
    }

    private func update(at time: Time? = nil) {
        let decisions = core.advance(to: time ?? synchronize())

        // Saved before anyone may send, so a credit is never spent unrecorded.
        if let store {
            let snapshot = core.snapshot

            if snapshot != savedSnapshot {
                store.save(snapshot)
                savedSnapshot = snapshot
            }
        }

        publishLimits()
        decisions.admitted.forEach { resume($0.id) }
        decisions.failed.forEach { resume($0.id, throwing: $0.reason) }
        scheduleWake()
    }

    private func publishLimits() {
        guard let onLimits else {
            return
        }

        let current = core.limits

        if current != limits {
            limits = current
            onLimits(current)
        }
    }

    private func scheduleWake() {
        wakeTask?.cancel()
        // Without waiting requests, only an observer needs to hear that a pause ended.
        let wakes = [core.nextWake(), onLimits == nil ? nil : core.nextResume()]

        guard let wake = wakes.compactMap(\.self).min() else {
            wakeTask = nil
            return
        }

        wakeTask = Task { [clock, deadline = start.advanced(by: wake), weak self] in
            try? await clock.sleep(until: deadline, tolerance: nil)

            if !Task.isCancelled {
                await self?.update()
            }
        }
    }
}
