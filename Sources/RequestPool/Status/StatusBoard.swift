import Foundation
import Synchronization

/// Collects what requests report and tells subscribers when their status changes.
final class StatusBoard: Sendable {
    fileprivate struct Activity {
        var runs = 0
        var status: ActivityStatus
    }

    fileprivate struct Channel {
        var activities: [String: Activity] = [:]
        var endpoints: Set<EndpointId> = []
        var queued = 0
        var running = 0
        var scopes: Set<ScopeId> = []
    }

    fileprivate struct Subscriber {
        /// `nil` for the whole pool.
        let channel: String?
        let continuation: AsyncStream<RequestStatus>.Continuation
        var last: RequestStatus
    }

    fileprivate struct State {
        var channels: [String: Channel] = [:]
        var limits: [ScopeId: ScopeLimit] = [:]
        var subscribers: [UUID: Subscriber] = [:]
        var unavailable: Set<EndpointId> = []
    }

    private let state = Mutex(State())

    // MARK: - Reading

    /// The status of one channel, or of all of them for `nil`.
    func status(_ channel: String?) -> RequestStatus {
        state.withLock { $0.status(channel) }
    }

    /// The current status, then every change. Only the latest is kept for a slow reader.
    func updates(_ channel: String?) -> AsyncStream<RequestStatus> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: RequestStatus.self,
            bufferingPolicy: .bufferingNewest(1)
        )

        let id = UUID()

        state.withLock {
            let status = $0.status(channel)
            $0.subscribers[id] = Subscriber(channel: channel, continuation: continuation, last: status)
            continuation.yield(status)
        }

        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { $0.subscribers[id] = nil }
        }

        return stream
    }

    // MARK: - Events

    func add(_ channel: String) {
        state.withLock {
            if $0.channels[channel] == nil {
                $0.channels[channel] = Channel()
            }
        }
    }

    /// Forgets a channel. Requests it still has are no longer counted.
    func remove(_ channel: String) {
        change { $0.channels[channel] = nil }
    }

    func note(_ phase: RequestPhase, context: RequestContext, endpoint: RequestEndpoint) {
        change { state in
            state.note(phase, endpoint: endpoint.id)
            state.channels[context.channel]?.note(phase, activity: context.activity, endpoint: endpoint)
        }
    }

    /// Streams aren't counted, but their scopes and servers are shown.
    func noteStream(_ phase: RequestPhase, context: RequestContext, endpoint: RequestEndpoint) {
        change { state in
            state.note(phase, endpoint: endpoint.id)
            state.channels[context.channel]?.use(endpoint)
        }
    }

    func setLimits(_ limits: [ScopeId: ScopeLimit]) {
        change { $0.limits = limits }
    }

    func start(_ activity: String, channel: String) {
        change { $0.channels[channel]?.start(activity, channel: channel) }
    }

    /// Ends a run of an activity. `error` is `nil` if it succeeded.
    func end(_ activity: String, channel: String, error: (any Error)?, date: Date) {
        change { $0.channels[channel]?.end(activity, error: error, date: date) }
    }

    private func change(_ body: (inout State) -> Void) {
        state.withLock { state in
            body(&state)

            for (id, subscriber) in state.subscribers {
                let status = state.status(subscriber.channel)

                if status != subscriber.last {
                    state.subscribers[id]?.last = status
                    subscriber.continuation.yield(status)
                }
            }
        }
    }
}

// MARK: - Rules

private extension StatusBoard.State {
    mutating func note(_ phase: RequestPhase, endpoint: EndpointId) {
        guard case let .settled(outcome) = phase else {
            return
        }

        switch outcome {
        case .failed, .quota, .success: unavailable.remove(endpoint)
        // Says little by itself: the request may have been cancelled.
        case .lost: break
        case .unavailable, .unreachable: unavailable.insert(endpoint)
        }
    }

    func status(_ name: String?) -> RequestStatus {
        let channels: [StatusBoard.Channel] = if let name {
            self.channels[name].map { [$0] } ?? []
        } else {
            Array(self.channels.values)
        }

        let endpoints = channels.reduce(into: Set()) { $0.formUnion($1.endpoints) }
        let scopes = channels.reduce(into: Set()) { $0.formUnion($1.scopes) }

        var status = RequestStatus()
        status.activities = channels
            .flatMap { $0.activities.values.map(\.status) }
            .sorted { ($0.id.channel, $0.id.activity) < ($1.id.channel, $1.id.activity) }
        status.limits = limits.filter { scopes.contains($0.key) }
        status.queued = channels.reduce(0) { $0 + $1.queued }
        status.running = channels.reduce(0) { $0 + $1.running }
        status.unavailable = unavailable.intersection(endpoints)
        return status
    }
}

private extension StatusBoard.Channel {
    mutating func note(_ phase: RequestPhase, activity: String?, endpoint: RequestEndpoint) {
        use(endpoint)
        let (queuedChange, runningChange) = switch phase {
        case .queued: (1, 0)
        case .running: (-1, 1)
        case .settled: (0, -1)
        case .withdrawn: (-1, 0)
        }

        queued += queuedChange
        running += runningChange

        guard let activity else {
            return
        }

        activities[activity]?.status.queued += queuedChange
        activities[activity]?.status.running += runningChange

        if case .settled = phase {
            activities[activity]?.status.finished += 1
        }
    }

    mutating func use(_ endpoint: RequestEndpoint) {
        endpoints.insert(endpoint.id)
        scopes.insert(endpoint.rateScope.id)
        scopes.formUnion(endpoint.periodScopes.map(\.id))
    }

    mutating func start(_ name: String, channel: String) {
        var activity = activities[name]
            ?? StatusBoard.Activity(status: ActivityStatus(id: .init(activity: name, channel: channel)))

        if activity.runs == 0 {
            activity.status.finished = 0
        }

        activity.runs += 1
        activity.status.isRunning = true
        activities[name] = activity
    }

    mutating func end(_ name: String, error: (any Error)?, date: Date) {
        guard var activity = activities[name], activity.runs > 0 else {
            return
        }

        activity.runs -= 1
        activity.status.isRunning = activity.runs > 0

        if let error {
            // Nothing went wrong if the caller stopped it.
            if !error.isCancellation {
                activity.status.lastFailure = ActivityFailure(date: date, error: error)
            }
        } else {
            activity.status.lastFailure = nil
            activity.status.lastSuccess = date
        }

        activities[name] = activity
    }
}

private extension Error {
    var isCancellation: Bool {
        switch self as any Error {
        case is CancellationError, RequestPoolError.interrupted(.cancelled), RequestPoolError.notSent(.cancelled): true
        default: false
        }
    }
}
