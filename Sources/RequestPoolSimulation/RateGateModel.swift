import RequestPool

/// Today's WalletKit `RateGate` with a confirmed rate, as a value. A test checks it against a copy of the actor.
///
/// It has no critical priority (submissions share the interactive lane), counts calls rather than cost, and
/// limits no concurrency.
package struct RateGateModel: SimulatedScheduler {
    package enum Lane: Double, CaseIterable, Sendable {
        case approvals = 4
        case backfill = 1
        case balances = 8
        case interactive = 16
        case nfts = 2
        // Also weighs 8; raw values must differ.
        case polling = 8.000001

        var weight: Double {
            rawValue.rounded()
        }
    }

    private struct Waiter {
        let id: Int
        let queuedAt: Duration
        let request: ScheduledRequest
    }

    private let interval: Duration
    private let lane: @Sendable (Priority) -> Lane
    private var lastId = 0
    private var nextAllowed = Duration.zero
    private var now = Duration.zero
    private var passes: [Lane: Double] = [:]
    private var queues: [Lane: [Waiter]] = [:]
    private var virtualTime = 0.0

    package init(callsPerSecond: Double, lane: @escaping @Sendable (Priority) -> Lane) {
        interval = .seconds(1 / callsPerSecond)
        self.lane = lane
    }

    package mutating func drop(_ id: Int, at time: Duration) {
        now = time

        for lane in queues.keys {
            queues[lane]?.removeAll { $0.id == id }
        }
    }

    package mutating func enqueue(_ request: ScheduledRequest, at time: Duration) -> Int? {
        now = time
        lastId += 1
        let lane = lane(request.priority)

        if queues[lane, default: []].isEmpty {
            passes[lane] = max(passes[lane] ?? 0, virtualTime)
        }

        queues[lane, default: []].append(Waiter(id: lastId, queuedAt: time, request: request))
        return lastId
    }

    package mutating func finish(_: Int, _: AttemptOutcome, at time: Duration) {
        now = time
    }

    package mutating func nextAdmissions(at time: Duration) -> [SchedulerCore.Admission] {
        now = time

        let lane = queues.filter { !$0.value.isEmpty }.keys.min { lhs, rhs in
            let (left, right) = (passes[lhs] ?? 0, passes[rhs] ?? 0)
            return left == right ? lhs.rawValue > rhs.rawValue : left < right
        }

        guard now >= nextAllowed, let lane, let waiter = queues[lane]?.removeFirst() else {
            return []
        }

        virtualTime = passes[lane] ?? virtualTime
        passes[lane] = virtualTime + 1 / lane.weight
        nextAllowed = now + interval
        return [
            SchedulerCore.Admission(
                cost: waiter.request.cost,
                id: waiter.id,
                isExtraSlot: false,
                queuedAt: waiter.queuedAt,
                request: waiter.request,
                time: now
            )
        ]
    }

    package func nextWake() -> Duration? {
        queues.values.contains { !$0.isEmpty } ? max(now, nextAllowed) : nil
    }
}
