import Foundation
@testable import RequestPool
import RequestPoolSimulation
import Testing

/// The acceptance criteria of the prototype, and properties that hold for any workload.
struct WorkloadTests {
    private static let cap = 1.25

    private func randomSources(seed: UInt64) -> [Source] {
        var generator = SeededGenerator(seed: seed)

        return ([.critical] + Priority.allWeighted).map { priority in
            let slowest = Double.random(in: 0.1 ... 3, using: &generator)
            return Source(
                Workload.request(priority, channel: "\(Int.random(in: 1 ... 3, using: &generator))"),
                .backlog(Int.random(in: 2 ... 5, using: &generator)),
                costs: (0 ..< 3).map { _ in Double(Int.random(in: 1 ... 10, using: &generator)) },
                latency: 0.05 ... slowest,
                cancelledShare: Double.random(in: 0 ... 0.3, using: &generator)
            )
        }
    }

    // MARK: - Acceptance

    @Test func equalCostsMeetTheCriteria() throws {
        let workload = Workload.fiveAccounts(mixedCosts: false)
        let report = Report(workload.run(.qualifyShare), from: .seconds(60), to: workload.duration)
        let today = Report(try #require(workload.runRateGate()), from: .seconds(60), to: workload.duration)
        let interval = 0.1

        #expect(try #require(report.waits["critical"]).p95 <= 2 * interval)
        // Wakes are rounded up, which adds microseconds.
        #expect(try #require(report.waits["balances"]).p95 <= #require(today.waits["balances"]).p95 + 0.001)
        #expect(report.rateUse(perSecond: 10) >= 0.95)
    }

    @Test func mixedCostsMeetTheCriteria() {
        let workload = Workload.fiveAccounts(mixedCosts: true)
        let report = Report(workload.run(.qualifyShare), from: .seconds(60), to: workload.duration)

        #expect(report.largestWeightedCostAhead <= Self.cap * workload.policy.largestCost)
    }

    // MARK: - Any workload

    @Test(arguments: 1 ... 12)
    func randomRunsKeepEveryLimit(seed: UInt64) {
        let policy = RatePolicy.known(perSecond: 20, burst: 20, largestCost: 10)
        var core = SchedulerCore(creditCapRule: seed.isMultiple(of: 2) ? .qualifyShare : .limitCritical)
        core.configure(Workload.scope, policy)
        var simulation = Simulation(scheduler: core, sources: randomSources(seed: seed), seed: seed)
        simulation.run(until: .seconds(900))
        let log = simulation.log

        // Bucket: cost admitted since any moment is at most burst + rate × time.
        var level = 20.0
        var last = Duration.zero

        for completion in log {
            let time = completion.admission.time
            level = min(20, level + 20 * (time - last).inSeconds) - completion.admission.cost
            last = time
            #expect(level >= -1e-6)
        }

        // Slots: 6 for anyone, 2 more for critical work.
        var running: [(end: Duration, isExtra: Bool)] = []

        for completion in log {
            running.removeAll { $0.end <= completion.admission.time }
            running.append((completion.finishedAt, completion.admission.isExtraSlot))
            #expect(running.count { !$0.isExtra } <= 6)
            #expect(running.count { $0.isExtra } <= 2)
            #expect(!completion.admission.isExtraSlot || completion.admission.request.priority.isCritical)
        }

        // Nobody is admitted twice, and nothing stalls.
        #expect(Set(log.map(\.admission.id)).count == log.count)
        #expect(zip(log, log.dropFirst()).allSatisfy { $1.admission.time - $0.admission.time < .seconds(5) })
    }

    /// Slots never bind here, so the targets apply in full.
    @Test(arguments: 1 ... 12)
    func randomRunsStayCloseToTheSharesOwed(seed: UInt64) {
        var core = SchedulerCore()
        core.configure(Workload.endpoint, EndpointPolicy(slots: 1000))
        core.configure(Workload.scope, .known(perSecond: 20, burst: 20, largestCost: 10))
        var simulation = Simulation(scheduler: core, sources: randomSources(seed: seed), seed: seed)
        simulation.run(until: .seconds(2000))
        let report = Report(simulation, to: .seconds(2000))

        #expect(report.largestShortfall(target: 0.2) { !$0.isCritical } <= Self.cap * 10)
        // Two levels of sharing add up, so the lowest priority can trail by slightly more than one request.
        #expect(report.largestShortfall(target: 1 / 270) { $0 == .backfill } <= 1.5 * 10)
    }

    @Test func runsRepeatExactly() {
        let workload = Workload.allSlotsBusy()
        let runs = (0 ..< 2).map { _ in workload.run(.qualifyShare).log.map(\.admission) }
        #expect(runs[0] == runs[1])
    }

    // MARK: - Today's pacing

    @Test func theModelOfTodaysGateMatchesTheRealOne() async throws {
        let clock = ManualClock()
        let gate = RateGate(clock: clock, maxCallsPerSecond: 10)
        let lanes: [(RequestLane, Priority)] = [
            (.backfill, .backfill), (.balances, .balances), (.interactive, .interactive), (.nfts, .nfts)
        ]
        let order = Order()
        try await gate.acquire(lane: .backfill)
        var tasks: [Task<Void, any Error>] = []

        for (lane, _) in lanes {
            for _ in 0 ..< 20 {
                tasks.append(Task {
                    try await gate.acquire(lane: lane)
                    await order.append(lane.rawValue)
                })
            }
        }

        // The gate doesn't expose its queue; give every task time to reach it.
        try await Task.sleep(for: .milliseconds(200))

        for count in 1 ... 80 {
            clock.advance(by: .milliseconds(100))
            #expect(await eventually { await order.names.count == count })
            // Lets the gate schedule its next wake before time moves again.
            try await Task.sleep(for: .milliseconds(2))
        }

        var model = RateGateModel(callsPerSecond: 10) { priority in
            RateGateModel.Lane.allCases.first { "\($0)" == priority.name } ?? .interactive
        }

        _ = model.enqueue(request(.backfill), at: .zero)
        _ = model.nextAdmissions(at: .zero)
        lanes.forEach { lane in (0 ..< 20).forEach { _ in _ = model.enqueue(request(lane.1), at: .zero) } }
        var modelled: [String] = []

        while let wake = model.nextWake() {
            modelled += model.nextAdmissions(at: wake).map(\.request.priority.name)
        }

        #expect(await order.names == modelled)
    }
}

private actor Order {
    private(set) var names: [String] = []

    func append(_ name: String) {
        names.append(name)
    }
}
