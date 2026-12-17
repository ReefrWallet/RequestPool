import Foundation
import RequestPoolSimulation
import Testing
@testable import RequestPool

struct AdmissionTests {
    // MARK: - Cost

    @Test func admittedCostStaysWithinBurstPlusRate() {
        let policy = RatePolicy.known(perSecond: 1.5, burst: 10, largestCost: 10, oversize: .split)
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy(slots: 1_000, criticalSlots: 1_000))
        core.configure(scope, policy)
        var simulation = Simulation(
            scheduler: core,
            sources: [
                Source(request(.critical), .backlog(5), costs: [1, 2, 5], latency: 0.1 ... 3),
                Source(request(.balances), .backlog(5), costs: [1, 5, 10], latency: 0.1 ... 3)
            ]
        )

        simulation.run(until: .hours(1))
        let admissions = simulation.log.map { (time: $0.admission.time, cost: $0.admission.cost) }

        for (index, first) in admissions.enumerated() {
            var cost = 0.0

            for next in admissions[index...] {
                let elapsed = (next.time - first.time).inSeconds

                guard elapsed <= 60 else {
                    break
                }

                cost += next.cost
                #expect(cost <= 10 + 1.5 * elapsed + 1e-6)
            }

            // Hyperliquid's documented limit: 100 calls in any minute.
            #expect(cost <= 100)
        }
    }

    @Test func oversizedRequestsAreSplitOrRejected() {
        let split = RatePolicy.known(perSecond: 1.5, burst: 10, largestCost: 10, oversize: .split)
        #expect(split.batches(callCount: 25) == [10, 10, 5])
        #expect(split.batches(callCount: 10) == [10])
        #expect(RatePolicy.known(perSecond: 1, burst: 10, largestCost: 10).batches(callCount: 11) == nil)

        var core = SchedulerCore.make(split)
        #expect(core.enqueue(request(cost: 11), at: .zero) == .failure(.tooLarge(largestCost: 10)))
    }

    // MARK: - Slots

    @Test func onlyCriticalRequestsUseTheExtraSlots() {
        var core = SchedulerCore.make(.adaptive())
        (0 ..< 10).forEach { _ in _ = core.add(request(), at: .zero) }
        #expect(core.admitted(at: .zero).count == 6)

        let critical = (0 ..< 3).map { _ in core.add(request(.critical), at: .zero) }
        #expect(core.admitted(at: .zero) == Array(critical.prefix(2)))
        #expect(core.slotsInUse(node) == (6, 2))
    }

    @Test func aFailureOf503DelaysOnlyThatRequest() {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        let delayed = try? core.enqueue(request(), at: .zero, notBefore: .seconds(30)).get()
        let other = core.add(request(), at: .zero)

        #expect(core.admitted(at: .zero) == [other])
        #expect(core.nextWake() == .seconds(30))
        #expect(core.admitted(at: .seconds(30)) == [delayed])
    }

    // MARK: - Order

    @Test func criticalRequestsPassEveryQueuedRequest() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1))
        let first = core.add(request(), at: .zero)
        #expect(core.admitted(at: .zero) == [first])

        for priority in Priority.allWeighted {
            _ = core.add(request(priority), at: .zero)
        }

        let critical = core.add(request(.critical), at: .zero)
        #expect(core.admitted(at: .seconds(1.001)) == [critical])
    }

    @Test func weightedRequestsShareByWeight() {
        let workload = [Priority.interactive, .balances, .backfill].map {
            Source(request($0), .backlog(3), latency: 0.1 ... 0.1)
        }

        var simulation = Simulation(
            scheduler: SchedulerCore.make(.known(perSecond: 10, burst: 1)),
            sources: workload
        )

        simulation.run(until: .seconds(2_500))
        let report = Report(simulation, to: .seconds(2_500))

        #expect(abs(report.share("interactive") - 16.0 / 25) < 0.001)
        #expect(abs(report.share("balances") - 8.0 / 25) < 0.001)
        #expect(abs(report.share("backfill") - 1.0 / 25) < 0.001)
    }

    @Test func channelsTakeTurnsWithinAPriority() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1))
        let busy = (0 ..< 4).map { _ in core.add(request(channel: "a"), at: .zero) }
        let other = (0 ..< 2).map { _ in core.add(request(channel: "b"), at: .zero) }
        var order: [RequestId] = []

        for second in 0 ..< 6 {
            order += core.admitted(at: .seconds(Double(second) * 1.001))
        }

        #expect(order == [busy[0], other[0], busy[1], other[1], busy[2], busy[3]])
    }

    @Test func anIdlePriorityDoesNotSaveUpTurns() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1))
        var time = Duration.zero

        for _ in 0 ..< 100 {
            let id = core.add(request(.interactive), at: time)
            #expect(core.admitted(at: time) == [id])
            core.finish(id, .success, at: time)
            time += .seconds(1.001)
        }

        let first = core.add(request(.interactive), at: time)
        let backfill = (0 ..< 5).map { _ in core.add(request(.backfill), at: time) }
        #expect(core.admitted(at: time) == [first])
        let late = core.add(request(.interactive), at: time)
        #expect(core.admitted(at: time + .seconds(1.001)) == [late])
        #expect(core.admitted(at: time + .seconds(2.002)) == [backfill[0]])
    }

    @Test func cheapRequestsDoNotOvertakeTheNextExpensiveOne() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 10, largestCost: 10))
        let drain = core.add(request(cost: 10), at: .zero)
        #expect(core.admitted(at: .zero) == [drain])

        let expensive = core.add(request(.interactive, cost: 10), at: .zero)
        _ = core.add(request(.backfill, cost: 1), at: .zero)
        #expect(core.admitted(at: .seconds(9)).isEmpty)
        #expect(core.admitted(at: .seconds(10.001)) == [expensive])
    }
}
