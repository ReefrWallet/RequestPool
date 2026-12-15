/// A request as the scheduler sees it.
package struct ScheduledRequest: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        /// Holds one of the endpoint's stream places instead of a request slot.
        case stream
        case unary
    }

    package var channel: String
    package var cost: Double
    package var endpoint: EndpointId
    package var kind: Kind
    /// Longest pause to wait out; `nil` for any that ends before the deadline.
    package var pauseLimit: Duration?
    package var periodScopes: [ScopeId]
    package var priority: Priority
    package var rateScope: ScopeId

    package init(
        endpoint: EndpointId,
        rateScope: ScopeId,
        periodScopes: [ScopeId] = [],
        priority: Priority,
        channel: String = "",
        cost: Double = 1,
        kind: Kind = .unary,
        pauseLimit: Duration? = nil
    ) {
        precondition(cost.isFinite && cost > 0)
        self.channel = channel
        self.cost = cost
        self.endpoint = endpoint
        self.kind = kind
        self.pauseLimit = pauseLimit
        self.periodScopes = periodScopes
        self.priority = priority
        self.rateScope = rateScope
    }
}

package struct WaitingRequest: Sendable {
    package let deadline: Time?
    package let id: RequestId
    package let notBefore: Time
    package let queuedAt: Time
    package let request: ScheduledRequest
}

/// Waiting requests of one priority in one rate scope. Channels take turns; each is first in, first out.
struct Lane {
    /// Virtual finish time of the last request served, in cost per weight.
    var lastFinish = 0.0

    private(set) var isEmpty = true
    /// Channels in the order of their next turns.
    private var channels: [String] = []
    private var queues: [String: [WaitingRequest]] = [:]

    var waiting: some Sequence<WaitingRequest> {
        channels.lazy.flatMap { queues[$0] ?? [] }
    }

    mutating func append(_ waiting: WaitingRequest) {
        let channel = waiting.request.channel

        if queues[channel] == nil {
            channels.append(channel)
        }

        queues[channel, default: []].append(waiting)
        isEmpty = false
    }

    func first(where predicate: (WaitingRequest) -> Bool) -> WaitingRequest? {
        for channel in channels {
            if let match = queues[channel]?.first(where: predicate) {
                return match
            }
        }

        return nil
    }

    /// Removes a request. If it was served, its channel goes to the back.
    mutating func remove(_ id: RequestId, channel: String, isServed: Bool) {
        guard let index = queues[channel]?.firstIndex(where: { $0.id == id }) else {
            return
        }

        queues[channel]?.remove(at: index)
        let isDrained = queues[channel]?.isEmpty == true

        if isDrained {
            queues[channel] = nil
        }

        if isDrained || isServed {
            channels.removeAll { $0 == channel }
        }

        if isServed, !isDrained {
            channels.append(channel)
        }

        isEmpty = channels.isEmpty
    }
}

/// One rate scope: its budget, its waiting requests, and the credit weighted work has earned there.
struct ScopeState {
    /// A weighted request whose turn is due.
    struct Hold {
        let cost: Double
        let id: RequestId
        let since: Time
    }

    var budget: RateBudget
    /// Cost owed to weighted work for critical admissions. At most 1.25 times the scope's largest cost.
    var credit = 0.0
    var hold: Hold?
    var lanes: [Priority: Lane] = [:]
    var virtualTime = 0.0

    var hasWaiting: Bool {
        lanes.values.contains { !$0.isEmpty }
    }

    var waiting: [WaitingRequest] {
        lanes.values.flatMap { Array($0.waiting) }
    }

    mutating func enqueue(_ waiting: WaitingRequest) {
        var lane = lanes[waiting.request.priority] ?? Lane()

        // A lane that was idle can't have saved up turns.
        if lane.isEmpty {
            lane.lastFinish = max(lane.lastFinish, virtualTime)
        }

        lane.append(waiting)
        lanes[waiting.request.priority] = lane
    }

    func firstCritical(where predicate: (WaitingRequest) -> Bool) -> WaitingRequest? {
        lanes[.critical]?.first(where: predicate)
    }

    /// The weighted request that finishes first in virtual time; ties go to the higher weight.
    func nextWeighted(where predicate: (WaitingRequest) -> Bool) -> WaitingRequest? {
        var best: WaitingRequest?
        var bestRank = (finish: Double.infinity, inverseWeight: 0.0)

        for (priority, lane) in lanes {
            guard let weight = priority.weight, let head = lane.first(where: predicate) else {
                continue
            }

            let rank = (finish: lane.lastFinish + head.request.cost / weight, inverseWeight: 1 / weight)

            if best == nil || rank < bestRank || rank == bestRank && head.id < (best?.id ?? 0) {
                best = head
                bestRank = rank
            }
        }

        return best
    }

    /// Records a weighted admission against its lane's share and the credit.
    mutating func serve(_ waiting: WaitingRequest) {
        let request = waiting.request

        if let weight = request.priority.weight {
            let finish = (lanes[request.priority]?.lastFinish ?? virtualTime) + request.cost / weight
            lanes[request.priority]?.lastFinish = finish
            virtualTime = max(virtualTime, finish)
            credit = max(0, credit - request.cost)
        }

        remove(waiting, isServed: true)
    }

    mutating func remove(_ waiting: WaitingRequest, isServed: Bool = false) {
        lanes[waiting.request.priority]?.remove(
            waiting.id,
            channel: waiting.request.channel,
            isServed: isServed
        )

        if hold?.id == waiting.id {
            hold = nil
        }
    }
}
