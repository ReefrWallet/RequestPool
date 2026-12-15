import Foundation
@testable import RequestPool
import RequestPoolSimulation
import Testing

struct MinimumShareTests {
    private let weightedShare: (Priority) -> Bool = { !$0.isCritical }

    /// A scope where every ordinary slot runs a slow backfill request.
    private func fullSlots(_ rule: CreditCapRule = .qualifyShare) -> (core: SchedulerCore, running: [RequestId]) {
        var core = SchedulerCore.make(.known(perSecond: 1000, burst: 100), rule: rule)
        let running = (0 ..< 6).map { _ in core.add(request(), at: .zero) }
        precondition(core.admitted(at: .zero) == running)
        return (core, running)
    }

    // MARK: - Turns

    @Test func theFifthTurnGoesToWeightedWork() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1), slots: 100)
        let critical = (0 ..< 8).map { _ in core.add(request(.critical), at: .zero) }
        let backfill = (0 ..< 2).map { _ in core.add(request(), at: .zero) }
        var order: [RequestId] = []

        for second in 0 ..< 10 {
            order += core.admitted(at: .seconds(Double(second) * 1.001))
        }

        #expect(order == critical[0 ..< 4] + [backfill[0]] + critical[4 ..< 8] + [backfill[1]])
    }

    @Test func aHeldExpensiveRequestIsNotReplacedByCheaperOnes() throws {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 20, largestCost: 20), slots: 100)
        let expensive = core.add(request(.interactive, cost: 20), at: .zero)
        (0 ..< 100).forEach { _ in _ = core.add(request(.critical), at: .zero) }
        (0 ..< 5).forEach { _ in _ = core.add(request(.backfill, cost: 2), at: .zero) }
        var admitted: [(id: RequestId, time: Duration)] = []
        var time = Duration.zero

        while !admitted.contains(where: { $0.id == expensive }), time < .seconds(200) {
            admitted += core.admitted(at: time).map { ($0, time) }
            time += .milliseconds(500)
        }

        // 80 critical units earn 20 of credit; then nothing else spends until the 20 are there.
        #expect(admitted.count == 81)
        #expect(admitted.last?.id == expensive)
        #expect(try #require(admitted.last).time <= .seconds(81))
    }

    @Test func aCancelledHoldPassesItsTurnOn() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1), slots: 100)
        (0 ..< 10).forEach { _ in _ = core.add(request(.critical), at: .zero) }
        let first = core.add(request(.interactive), at: .zero)
        let second = core.add(request(.backfill), at: .zero)

        for second in 0 ..< 4 {
            _ = core.admitted(at: .seconds(Double(second) * 1.001))
        }

        #expect(core.credit(scope) == 1)
        _ = core.advance(to: .seconds(3.5))
        #expect(core.heldRequest(scope) == first)
        core.cancel(first, at: .seconds(3.6))
        _ = core.advance(to: .seconds(3.6))
        #expect(core.heldRequest(scope) == second)
        #expect(core.admitted(at: .seconds(4.1)) == [second])
    }

    @Test func creditIsClearedWhenWeightedWorkIsCancelledOrPaused() {
        for isCancelled in [true, false] {
            var core = SchedulerCore.make(.known(perSecond: 1, burst: 1), slots: 100)
            (0 ..< 10).forEach { _ in _ = core.add(request(.critical), at: .zero) }
            let weighted = core.add(request(periods: ["day"]), at: .zero)

            for second in 0 ..< 3 {
                _ = core.admitted(at: .seconds(Double(second) * 1.001))
            }

            #expect(core.credit(scope) == 0.75)

            if isCancelled {
                core.cancel(weighted, at: .seconds(2.5))
            } else {
                var other = request(scope: "other", periods: ["day"])
                other.endpoint = "other"
                let id = core.add(other, at: .seconds(2.5))
                #expect(core.admitted(at: .seconds(2.5)) == [id])
                core.finish(id, .quota(.period("day")), at: .seconds(2.5))
            }

            _ = core.advance(to: .seconds(2.6))
            #expect(core.credit(scope) == 0)
        }
    }

    @Test func aCriticalOnlyRunEarnsNoCredit() {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 1), slots: 1000)
        var time = Duration.zero

        for _ in 0 ..< 500 {
            let id = core.add(request(.critical), at: time)
            #expect(core.admitted(at: time) == [id])
            time += .seconds(1.001)
        }

        #expect(core.credit(scope) == 0)

        // A burst of weighted work doesn't hold up the next submission.
        let last = core.add(request(.critical), at: time)
        _ = core.admitted(at: time)
        (0 ..< 100).forEach { _ in _ = core.add(request(), at: time) }
        let submission = core.add(request(.critical), at: time)
        #expect(last < submission)
        #expect(core.admitted(at: time + .seconds(1.001)) == [submission])
    }

    // MARK: - Slots

    @Test func aHeldRequestTakesTheFirstOrdinarySlotFreed() {
        for rule in CreditCapRule.allCases {
            var (core, running) = fullSlots(rule)
            let held = core.add(request(.balances), at: .seconds(1))
            var time = Duration.seconds(1)

            for _ in 0 ..< 4 {
                let id = core.add(request(.critical), at: time)
                #expect(core.admitted(at: time) == [id])
                core.finish(id, .success, at: time)
                time += .milliseconds(100)
            }

            // Critical requests are waiting too, but the slot belongs to the held one.
            (0 ..< 4).forEach { _ in _ = core.add(request(.critical), at: time) }
            _ = core.advance(to: time)
            core.finish(running[0], .success, at: time)
            #expect(core.admitted(at: time).first == held, "\(rule)")
        }
    }

    @Test func aFreeSlotIsKeptWhileAHeldRequestsBudgetRefills() {
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy(slots: 1))
        core.configure(scope, .known(perSecond: 1, burst: 1))
        let held = core.add(request(.balances), at: .zero)

        for second in 0 ..< 4 {
            let time = Duration.seconds(Double(second) * 1.001)
            let id = core.add(request(.critical), at: time)
            #expect(core.admitted(at: time) == [id])
            core.finish(id, .success, at: time)
        }

        // Critical work of another scope can pay, but takes an extra slot.
        let other = core.add(request(.critical, scope: "other"), at: .seconds(3.5))
        #expect(core.admitted(at: .seconds(3.5)) == [other])
        #expect(core.slotsInUse(node) == (0, 1))
        #expect(core.admitted(at: .seconds(4.1)) == [held])
    }

    @Test func creditAtTheCapStopsCriticalWorkOnlyUnderTheStrictRule() {
        var starts: [CreditCapRule: [Duration]] = [:]

        for rule in CreditCapRule.allCases {
            var (core, running) = fullSlots(rule)
            _ = core.add(request(.balances), at: .seconds(1))
            var time = Duration.seconds(1)
            var last: RequestId?

            for _ in 0 ..< 20 {
                let id = core.add(request(.critical), at: time)
                last = id

                if core.admitted(at: time).contains(id) {
                    core.finish(id, .success, at: time)
                    starts[rule, default: []].append(time)
                }

                time += .milliseconds(100)
            }

            // The held request starts; waiting critical work follows at once.
            core.finish(running[0], .success, at: .seconds(10))
            let resumed = core.admitted(at: .seconds(10))
            #expect(resumed.contains(last ?? 0) == false || rule == .limitCritical)
            #expect(resumed.count > 1 || rule == .qualifyShare)
        }

        #expect(starts[.qualifyShare]?.count == 20)
        #expect(starts[.limitCritical]?.count == 4)
    }

    /// Eight slow responses; then one of the extra slots frees.
    @Test(arguments: CreditCapRule.allCases, [false, true])
    func aSubmissionWaitsForAnExtraSlot(rule: CreditCapRule, isCreditAtCap: Bool) {
        var (core, running) = fullSlots(rule)
        let held = core.add(request(.balances), at: .seconds(1))

        if isCreditAtCap {
            for _ in 0 ..< 2 {
                let id = core.add(request(.critical), at: .seconds(1))
                _ = core.advance(to: .seconds(1))
                core.finish(id, .success, at: .seconds(1))
            }
        }

        let slow = (0 ..< 2).map { _ in core.add(request(.critical), at: .seconds(1)) }
        #expect(core.admitted(at: .seconds(1)) == slow)
        #expect(core.slotsInUse(node) == (6, 2))
        #expect(core.credit(scope) == (isCreditAtCap ? 1 : 0.5))

        let submission = core.add(request(.critical), at: .seconds(2))
        #expect(core.admitted(at: .seconds(2)).isEmpty)

        core.finish(slow[0], .success, at: .seconds(3))
        let mustWait = rule == .limitCritical && isCreditAtCap
        #expect(core.admitted(at: .seconds(3)) == (mustWait ? [] : [submission]))
        #expect(core.slotsInUse(node).extra == (mustWait ? 1 : 2))

        core.finish(running[0], .success, at: .seconds(9))
        #expect(core.admitted(at: .seconds(9)).first == held || !isCreditAtCap && rule == .limitCritical)
        #expect(core.waitingCount == 0)
    }

    // MARK: - Scopes

    @Test func creditStaysInItsScope() {
        // Hyperliquid weight and RPC calls use different units on the same endpoint.
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy(slots: 100))
        core.configure("weight", .known(perSecond: 10, burst: 100, largestCost: 60))
        core.configure("calls", .known(perSecond: 1.5, burst: 10, largestCost: 10))
        _ = core.add(request(cost: 20, scope: "weight"), at: .zero)
        (0 ..< 20).forEach { _ in _ = core.add(request(cost: 1, scope: "calls"), at: .zero) }
        _ = core.advance(to: .zero)
        #expect(core.waitingCount == 10)

        let critical = core.add(request(.critical, cost: 60, scope: "weight"), at: .zero)
        #expect(core.admitted(at: .zero) == [critical])
        #expect(core.credit("calls") == 0)
        #expect(core.budget("calls")?.tokens == 0)
        #expect(core.budget("weight")?.tokens == 20)
    }

    @Test func twoEndpointsShareOneScopesCredit() {
        var core = SchedulerCore()
        core.configure(scope, .known(perSecond: 1, burst: 1))
        (0 ..< 8).forEach { _ in _ = core.add(request(.critical, endpoint: "a"), at: .zero) }
        let weighted = core.add(request(endpoint: "b"), at: .zero)
        var order: [RequestId] = []

        for second in 0 ..< 5 {
            order += core.admitted(at: .seconds(Double(second) * 1.001))
        }

        #expect(order.last == weighted)
    }

    @Test func weightedWorkOfAnotherScopeKeepsGettingSlots() throws {
        // Critical work floods the endpoint from one scope; weighted work in another earns no credit from it.
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy())
        core.configure("busy", .known(perSecond: 100, burst: 100))
        core.configure("quiet", .known(perSecond: 5, burst: 5))
        var simulation = Simulation(
            scheduler: core,
            sources: [
                Source(request(.critical, scope: "busy"), .backlog(20), latency: 0.5 ... 1.5),
                Source(request(.backfill, scope: "quiet"), .backlog(5), latency: 0.5 ... 1.5)
            ]
        )

        simulation.run(until: .hours(1))

        let ordinary = simulation.log.filter { !$0.admission.isExtraSlot }
        let weighted = ordinary.filter { $0.sourceIndex == 1 }
        #expect(abs(Double(weighted.count) / Double(ordinary.count) - 0.2) < 0.005)

        // Never more than four critical starts in ordinary slots between two weighted ones.
        var run = 0

        for completion in ordinary.dropFirst(10) {
            run = completion.sourceIndex == 1 ? 0 : run + 1
            #expect(run <= 4)
        }

        #expect(simulation.scheduler.credit("busy") == 0)
        #expect(simulation.scheduler.credit("quiet") == 0)
        #expect(try #require(simulation.scheduler.budget("quiet")).rate == 5)
    }

    @Test func throttlingOneScopeLeavesTheOtherAlone() throws {
        var core = SchedulerCore()
        core.configure("a", .known(perSecond: 10, burst: 10))
        core.configure("b", .known(perSecond: 10, burst: 10))
        let first = core.add(request(scope: "a"), at: .zero)
        #expect(core.admitted(at: .zero) == [first])
        core.finish(first, .quota(.rate("a", end: .after(.seconds(60)))), at: .zero)

        _ = core.add(request(scope: "a"), at: .zero)
        let other = core.add(request(scope: "b"), at: .zero)
        #expect(core.admitted(at: .zero) == [other])
        #expect(try #require(core.budget("a")).rate == 5)
        #expect(try #require(core.budget("b")).rate == 10)
        #expect(try #require(core.budget("b")).tokens == 9)
    }

    @Test func throttlingASharedScopeSlowsBothHosts() {
        var core = SchedulerCore()
        core.configure(scope, .known(perSecond: 10, burst: 10))
        let first = core.add(request(endpoint: "a"), at: .zero)
        _ = core.admitted(at: .zero)
        core.finish(first, .quota(.rate(scope, end: .after(.seconds(60)))), at: .zero)

        _ = core.add(request(endpoint: "b"), at: .seconds(1))
        #expect(core.admitted(at: .seconds(59)).isEmpty)
    }

    // MARK: - Long runs

    @Test(arguments: [false, true])
    func sharesReachTheirTargetsUnderContention(mixedCosts: Bool) {
        let workload = Workload.saturated(mixedCosts: mixedCosts, duration: .hours(mixedCosts ? 4 : 1))
        let report = Report(workload.run(.qualifyShare), to: workload.duration)
        let largest = workload.policy.largestCost

        #expect(abs(report.weightedShare - 0.2) < 0.01)
        #expect(abs(report.share("backfill") * 270 - 1) < 0.1)
        #expect(report.rateUse(perSecond: 10) > 0.95)
        #expect(report.largestShortfall(target: 0.2, where: weightedShare) <= largest)
    }
}
