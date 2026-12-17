import Foundation
import RequestPoolSimulation
import Testing
@testable import RequestPool

/// The acceptance criteria of the prototype, and properties that hold for any workload.
struct WorkloadTests {
    /// Credit can pass its cap by a quarter of one request.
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

    @Test func equalCostsMeetTheCriteria() async throws {
        let reports = await simulate {
            let workload = Workload.fiveAccounts(mixedCosts: false)
            let today = workload.runRateGate().map { Report($0, from: .seconds(60), to: workload.duration) }
            return (Report(workload.run(), from: .seconds(60), to: workload.duration), today)
        }

        let report = reports.0
        let today = try #require(reports.1)
        let interval = 0.1

        #expect(try #require(report.waits["critical"]).p95 <= 2 * interval)
        // Wakes are rounded up, which adds microseconds.
        #expect(try #require(report.waits["balances"]).p95 <= #require(today.waits["balances"]).p95 + 0.001)
        #expect(report.rateUse(perSecond: 10) >= 0.95)
    }

    // MARK: - Any workload

    @Test(arguments: 1 ... 12)
    func randomRunsKeepEveryLimit(seed: UInt64) async {
        let log = await simulate {
            var core = SchedulerCore()
            core.configure(Workload.scope, .known(perSecond: 20, burst: 20, largestCost: 10))
            var simulation = Simulation(scheduler: core, sources: randomSources(seed: seed), seed: seed)
            simulation.run(until: .seconds(900))
            return simulation.log
        }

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
    func randomRunsStayCloseToTheSharesOwed(seed: UInt64) async {
        let (weighted, backfill) = await simulate {
            var core = SchedulerCore()
            core.configure(Workload.endpoint, EndpointPolicy(slots: 1_000))
            core.configure(Workload.scope, .known(perSecond: 20, burst: 20, largestCost: 10))
            var simulation = Simulation(scheduler: core, sources: randomSources(seed: seed), seed: seed)
            simulation.run(until: .seconds(2_000))
            let report = Report(simulation, to: .seconds(2_000))
            return (
                report.largestShortfall(target: 0.2) { !$0.isCritical },
                report.largestShortfall(target: 1 / 270) { $0 == .backfill }
            )
        }

        #expect(weighted <= Self.cap * 10)
        // Two levels of sharing add up, so the lowest priority can trail by slightly more than one request.
        #expect(backfill <= 1.5 * 10)
    }

    @Test func runsRepeatExactly() async {
        let runs = await simulate { (0 ..< 2).map { _ in Workload.allSlotsBusy().run().log.map(\.admission) } }
        #expect(runs[0] == runs[1])
    }

    // MARK: - Today's pacing

    @Test func theModelOfTodaysGateMatchesTheRealOne() async throws {
        let clock = ManualClock()
        let gate = RateGate(clock: clock, maxCallsPerSecond: 10)
        let lanes: [(RequestLane, Priority)] = [
            (.backfill, .backfill),
            (.balances, .balances),
            (.interactive, .interactive),
            (.nfts, .nfts)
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
