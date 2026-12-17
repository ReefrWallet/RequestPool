import RequestPool

package extension Priority {
    static let approvals = Priority.weighted("approvals", 4)
    static let backfill = Priority.weighted("backfill", 1)
    static let balances = Priority.weighted("balances", 8)
    static let confirmation = Priority.weighted("confirmation", 12)
    static let interactive = Priority.weighted("interactive", 16)
    static let nfts = Priority.weighted("nfts", 2)
    static let polling = Priority.weighted("polling", 8)
    static let prices = Priority.weighted("prices", 3)

    /// The app's weighted priorities. Their weights add up to 54.
    static let allWeighted: [Priority] = [
        approvals,
        backfill,
        balances,
        confirmation,
        interactive,
        nfts,
        polling,
        prices
    ]
}

/// One endpoint with one rate scope, and the requests sent to it.
package struct Workload {
    package let duration: Duration
    package let name: String
    package let policy: RatePolicy
    package let sources: [Source]

    package static let endpoint: EndpointId = "node"
    package static let scope: ScopeId = "node"

    package func run(seed: UInt64 = 1) -> Simulation<SchedulerCore> {
        var core = SchedulerCore()
        core.configure(Self.scope, policy)
        var simulation = Simulation(scheduler: core, sources: sources, seed: seed)
        simulation.run(until: duration)
        return simulation
    }

    /// Today's pacing of the same workload. `nil` if the rate isn't known.
    package func runRateGate(seed: UInt64 = 1) -> Simulation<RateGateModel>? {
        guard let limit = policy.limit else {
            return nil
        }

        let gate = RateGateModel(callsPerSecond: limit.perSecond) { priority in
            switch priority {
            case .approvals: .approvals
            case .backfill: .backfill
            case .balances: .balances
            case .nfts: .nfts
            case .polling: .polling
            default: .interactive
            }
        }

        var simulation = Simulation(scheduler: gate, sources: sources, seed: seed)
        simulation.run(until: duration)
        return simulation
    }

    package static func request(_ priority: Priority, channel: String = "") -> ScheduledRequest {
        ScheduledRequest(endpoint: endpoint, rateScope: scope, priority: priority, channel: channel)
    }

    // MARK: - Workloads

    /// Five accounts backfill one server while refreshing balances, polling and sending.
    package static func fiveAccounts(mixedCosts: Bool, seed: UInt64 = 1) -> Workload {
        let duration = Duration.seconds(3_600)
        var generator = SeededGenerator(seed: seed)
        var sources: [Source] = []
        let latency = mixedCosts ? 0.1 ... 2.0 : 0.2 ... 0.2

        for account in 1 ... 5 {
            let channel = "account-\(account)"
            let offset = Double(account) * 1.7
            let refreshes = stride(from: offset, to: 3_600, by: 30).flatMap { start in
                (0 ..< 10).map { _ in Duration.seconds(start) }
            }

            let polls = stride(from: offset / 2, to: 3_600, by: 12).map { Duration.seconds($0) }
            let sends = (0 ..< 60).map { _ in generator.seconds(60 ... 3_500) }

            sources += [
                Source(
                    request(.backfill, channel: channel),
                    .backlog(4),
                    costs: mixedCosts ? [1, 5, 20] : [1],
                    latency: latency
                ),
                Source(
                    request(.balances, channel: channel),
                    .times(refreshes),
                    costs: mixedCosts ? [1, 2, 5] : [1],
                    latency: latency
                ),
                Source(request(.polling, channel: channel), .times(polls), latency: latency),
                // Nonce, fees, simulation, submission.
                Source(
                    request(.critical, channel: channel),
                    .chains(starts: sends, length: 4),
                    costs: mixedCosts ? [1, 1, 3] : [1],
                    latency: latency
                )
            ]
        }

        return Workload(
            duration: duration,
            name: mixedCosts ? "Five accounts, mixed costs" : "Five accounts, equal costs",
            policy: .known(perSecond: 10, burst: mixedCosts ? 20 : 1, largestCost: mixedCosts ? 20 : 1),
            sources: sources
        )
    }

    /// Every priority always has work waiting.
    package static func saturated(mixedCosts: Bool, duration: Duration = .seconds(2 * 3_600)) -> Workload {
        let costs: [Double] = mixedCosts ? [1, 2, 5, 20] : [1]
        let latency = mixedCosts ? 0.05 ... 0.3 : 0.2 ... 0.2
        let sources = ([.critical] + Priority.allWeighted).flatMap { priority in
            (1 ... 2).map {
                Source(
                    request(priority, channel: "account-\($0)"),
                    .backlog(3),
                    costs: costs,
                    latency: latency
                )
            }
        }

        return Workload(
            duration: duration,
            name: mixedCosts ? "Saturated, mixed costs" : "Saturated, equal costs",
            policy: .known(perSecond: 10, burst: mixedCosts ? 20 : 1, largestCost: mixedCosts ? 20 : 1),
            sources: sources
        )
    }

    /// Slow backfill fills the ordinary slots while quick critical requests cycle through the extra ones.
    package static func slowOrdinarySlots(seed: UInt64 = 1) -> Workload {
        var generator = SeededGenerator(seed: seed)
        let submissions = (0 ..< 180).map { _ in generator.seconds(60 ... 3_500) }

        return Workload(
            duration: .seconds(3_600),
            name: "Slow ordinary slots",
            policy: .known(perSecond: 10, burst: 10),
            sources: [
                Source(request(.backfill, channel: "account-1"), .backlog(10), latency: 10 ... 30),
                Source(request(.critical, channel: "account-2"), .backlog(4), latency: 0.2 ... 0.6),
                Source(request(.critical, channel: "account-3"), .times(submissions), latency: 0.2 ... 0.6)
            ]
        )
    }

    /// Slow responses, some of them critical, keep all eight slots busy while submissions arrive.
    package static func allSlotsBusy(seed: UInt64 = 1) -> Workload {
        let hours = 4.0
        var generator = SeededGenerator(seed: seed)
        let submissions = (0 ..< Int(hours * 180)).map { _ in generator.seconds(60 ... hours * 3_600 - 100) }

        return Workload(
            duration: .seconds(hours * 3_600),
            name: "All eight slots busy",
            policy: .known(perSecond: 10, burst: 10),
            sources: [
                Source(request(.backfill, channel: "account-1"), .backlog(10), latency: 10 ... 30),
                Source(request(.critical, channel: "account-2"), .backlog(1), latency: 4 ... 12),
                Source(request(.critical, channel: "account-3"), .times(submissions), latency: 0.2 ... 0.6)
            ]
        )
    }
}
