import Foundation
@testable import RequestPool
import RequestPoolSimulation

let node: EndpointId = "node"
let scope: ScopeId = "scope"

func request(
    _ priority: Priority = .backfill,
    cost: Double = 1,
    endpoint: EndpointId = node,
    scope: ScopeId = scope,
    periods: [ScopeId] = [],
    channel: String = "",
    kind: ScheduledRequest.Kind = .unary
) -> ScheduledRequest {
    ScheduledRequest(
        endpoint: endpoint,
        rateScope: scope,
        periodScopes: periods,
        priority: priority,
        channel: channel,
        cost: cost,
        kind: kind
    )
}

extension SchedulerCore {
    static func make(
        _ policy: RatePolicy,
        slots: Int = 6,
        rule: CreditCapRule = .qualifyShare
    ) -> SchedulerCore {
        var core = SchedulerCore(creditCapRule: rule)
        core.configure(node, EndpointPolicy(slots: slots))
        core.configure(scope, policy)
        return core
    }

    /// Queues a request and returns its ID. Traps if it is refused.
    mutating func add(_ request: ScheduledRequest, at time: Time, waitLimit: Duration? = nil) -> RequestId {
        guard case let .success(id) = enqueue(request, at: time, waitLimit: waitLimit) else {
            fatalError("Refused")
        }

        return id
    }

    /// IDs admitted at `time`.
    mutating func admitted(at time: Time) -> [RequestId] {
        advance(to: time).admitted.map(\.id)
    }

    /// Sends one request to the scope's server and settles it at once.
    mutating func exchange(_ outcome: AttemptOutcome, at time: Time, cost: Double = 1) {
        let id = add(request(cost: cost), at: time)
        precondition(admitted(at: time) == [id], "Not admitted at \(time)")
        finish(id, outcome, at: time)
    }
}

extension Duration {
    static func hours(_ hours: Double) -> Duration {
        .seconds(hours * 3600)
    }
}
