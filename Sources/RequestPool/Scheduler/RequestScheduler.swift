import Foundation

/// What one attempt produced.
package struct Attempt<Value: Sendable>: Sendable {
    package let outcome: AttemptOutcome
    package let result: Result<Value, any Error>

    package init(_ outcome: AttemptOutcome, _ result: Result<Value, any Error>) {
        self.outcome = outcome
        self.result = result
    }
}

/// Which failed attempts may be sent again. Spent allowances, bans and lost replies never are.
package struct ReplayPolicy: Equatable, Sendable {
    package static let never = ReplayPolicy(retries: 0, onQuota: false, onUnavailable: false)
    package static let reads = ReplayPolicy(retries: 3, onQuota: true, onUnavailable: true)

    package var onQuota: Bool
    package var onUnavailable: Bool
    package var retries: Int

    package init(retries: Int, onQuota: Bool, onUnavailable: Bool) {
        self.onQuota = onQuota
        self.onUnavailable = onUnavailable
        self.retries = retries
    }

    func allows(_ outcome: AttemptOutcome, retry: Int) -> Bool {
        guard retry < retries else {
            return false
        }

        return switch outcome {
        case .failed, .lost, .success: false
        case let .quota(signal): onQuota && signal.window == .rate
        case .unavailable: onUnavailable
        }
    }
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
        willDispatch: (@Sendable () async -> Void)? = nil
    ) {
        self.clock = clock
        self.date = date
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
        operation: @Sendable () async -> Attempt<Value>
    ) async throws -> Value {
        let ticket = DispatchTicket()

        return try await withTaskCancellationHandler {
            var notBefore = Time.zero
            var remaining = waitLimit
            var retry = 0

            while true {
                let waitStart = now
                let id = try await admission(of: request, ticket: ticket, notBefore: notBefore, waitLimit: remaining)
                remaining = max(.zero, remaining - (now - waitStart))
                await willDispatch?()

                guard ticket.claimDispatch() else {
                    core.withdraw(id, at: synchronize())
                    update()
                    throw failure(.cancelled, ticket: ticket)
                }

                let attempt = await operation()
                core.finish(id, attempt.outcome, at: synchronize())
                update()

                guard replay.allows(attempt.outcome, retry: retry) else {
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

    // MARK: - Private

    private var now: Time {
        start.duration(to: clock.now)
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

        decisions.admitted.forEach { resume($0.id) }
        decisions.failed.forEach { resume($0.id, throwing: $0.reason) }
        scheduleWake()
    }

    private func scheduleWake() {
        wakeTask?.cancel()

        guard let wake = core.nextWake() else {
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
