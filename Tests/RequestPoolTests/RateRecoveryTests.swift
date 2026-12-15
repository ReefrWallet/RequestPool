import Foundation
@testable import RequestPool
import RequestPoolSimulation
import Testing

struct RateRecoveryTests {
    private let throttled = AttemptOutcome.quota(.rate(scope))

    private func simulate(
        _ policy: RatePolicy,
        _ sources: [Source],
        for duration: Duration,
        reply: @escaping Simulation<SchedulerCore>.Reply
    ) -> Simulation<SchedulerCore> {
        var simulation = Simulation(scheduler: SchedulerCore.make(policy), sources: sources, reply: reply)
        simulation.run(until: duration)
        return simulation
    }

    /// An unknown server cut to 8/s, its floor, at t = 1, so its first step tries 10/s.
    private func cutToEight() -> SchedulerCore {
        var core = SchedulerCore.make(.adaptive(floor: 8), slots: 100)
        var last = 0
        (0 ..< 80).forEach { _ in last = core.add(request(), at: .zero) }
        let ids = core.admitted(at: .zero)
        core.finish(last, throttled, at: .seconds(1))
        ids.dropLast().forEach { core.finish($0, .success, at: .seconds(1)) }
        return core
    }

    // MARK: - Cuts

    @Test func aCutNeverRaisesAKnownRate() throws {
        var core = SchedulerCore.make(.known(perSecond: 0.5, burst: 1))
        var rates: [Double] = []
        var time = Duration.zero

        for _ in 0 ..< 5 {
            core.exchange(throttled, at: time)
            let budget = try #require(core.budget(scope))
            rates.append(try #require(budget.rate))
            time = budget.pausedUntil + .seconds(20)
        }

        #expect(rates == [0.25, 0.125, 0.0625, 0.0625, 0.0625])
    }

    // MARK: - Unknown servers

    /// However little or much was sent before, that isn't evidence of what the server can take.
    @Test(arguments: [1, 80])
    func anUnknownServerStartsAtOnePerSecond(sent: Int) throws {
        var core = SchedulerCore.make(.adaptive(), slots: 100)
        let ids = (0 ..< sent).map { _ in core.add(request(), at: .zero) }
        #expect(core.admitted(at: .zero) == ids)
        ids.forEach { core.finish($0, throttled, at: .seconds(1)) }
        #expect(try #require(core.budget(scope)).rate == 1)
    }

    @Test func oneRequestGoesOutRightAfterTheCooldown() {
        var core = SchedulerCore.make(.adaptive(largestCost: 20), slots: 100)
        core.exchange(.quota(.rate(scope, end: .after(.seconds(90)))), at: .zero)
        let waiting = (0 ..< 4).map { _ in core.add(request(), at: .zero) }

        #expect(core.admitted(at: .seconds(89.999)).isEmpty)
        #expect(core.admitted(at: .seconds(90)) == [waiting[0]])
        #expect(core.admitted(at: .seconds(90.999)).isEmpty)
        #expect(core.admitted(at: .seconds(91)) == [waiting[1]])
        #expect(core.admitted(at: .seconds(92)) == [waiting[2]])
    }

    /// A node that takes batches of 20 doesn't save up 20 single calls.
    @Test func idleTimeEarnsOneRequest() {
        var core = SchedulerCore.make(.adaptive(largestCost: 20), slots: 100)
        core.exchange(throttled, at: .zero)
        _ = core.admitted(at: .seconds(25))
        let burst = (0 ..< 5).map { _ in core.add(request(), at: .seconds(25)) }
        #expect(core.admitted(at: .seconds(25)) == [burst[0]])
    }

    @Test func aLargeBatchStillGetsItsBudget() {
        var core = SchedulerCore.make(.adaptive(largestCost: 20), slots: 100)
        core.exchange(.quota(.rate(scope, end: .after(.zero))), at: .zero)
        let batch = core.add(request(cost: 20), at: .zero)
        #expect(core.admitted(at: .zero).isEmpty)
        #expect(core.nextWake().map { abs($0.inSeconds - 19) < 0.001 } == true)
        #expect(core.admitted(at: .seconds(18.9)).isEmpty)
        #expect(core.admitted(at: .seconds(19.001)) == [batch])
    }

    /// However long after the cooldown, as long as nothing has succeeded in between.
    @Test(arguments: [0, 20, 600])
    func everyFurtherRefusalHalvesTheRate(secondsLater: Int) throws {
        var core = SchedulerCore.make(.adaptive())
        var rates: [Double] = []
        var time = Duration.zero

        for _ in 0 ..< 4 {
            core.exchange(throttled, at: time)
            let budget = try #require(core.budget(scope))
            rates.append(try #require(budget.rate))
            time = budget.pausedUntil + .seconds(secondsLater)
        }

        #expect(rates == [1, 0.5, 0.25, 0.25])
    }

    @Test func aRefusalAfterASuccessHalvesTheRateToo() throws {
        var core = SchedulerCore.make(.adaptive())
        core.exchange(throttled, at: .zero)
        core.exchange(.success, at: .seconds(1))
        core.exchange(throttled, at: .seconds(2))
        #expect(try #require(core.budget(scope)).rate == 0.5)
    }

    @Test func aLowerLimitStatedByTheProviderWins() throws {
        for (allowed, expected) in [(0.4, 0.4), (50, 1)] {
            var core = SchedulerCore.make(.adaptive())
            core.exchange(.quota(.rate(scope, allowedRate: allowed)), at: .zero)
            #expect(try #require(core.budget(scope)).rate == expected)
        }
    }

    @Test func aKnownLowerLimitIsNeverRaisedToOnePerSecond() throws {
        var core = SchedulerCore.make(.known(perSecond: 0.5, burst: 1))
        core.exchange(throttled, at: .zero)
        #expect(try #require(core.budget(scope)).rate == 0.25)
    }

    // MARK: - Pauses

    @Test func the503NeverCutsARate() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        core.exchange(.unavailable(retryAfter: .seconds(30)), at: .zero)

        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 10)
        #expect(!budget.isPaused(at: .zero))
    }

    @Test func retryAfterIsNeverShortened() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        core.exchange(.quota(.rate(scope, end: .after(.hours(2)))), at: .zero)
        let id = core.add(request(), at: .seconds(1))

        #expect(core.admitted(at: .hours(2) - .seconds(1)).isEmpty)
        #expect(core.admitted(at: .hours(2) + .seconds(1)) == [id])
    }

    // MARK: - Late replies

    @Test func aLate429LengthensThePauseWithoutASecondCut() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        let first = core.add(request(), at: .zero)
        let second = core.add(request(), at: .zero)
        _ = core.admitted(at: .zero)

        core.finish(first, throttled, at: .seconds(1))
        core.finish(second, .quota(.rate(scope, end: .after(.seconds(40)))), at: .seconds(2))

        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 5)
        #expect(budget.pausedUntil == .seconds(42))
    }

    @Test func aLate429DoesNotEndANewerStep() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        core.exchange(throttled, at: .zero)
        let slow = core.add(request(), at: .seconds(20))
        #expect(core.admitted(at: .seconds(20)) == [slow])

        _ = core.advance(to: .seconds(31))
        #expect(try #require(core.budget(scope)).rate == 6.25)

        core.finish(slow, throttled, at: .seconds(35))
        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 6.25)
        #expect(budget.step != nil)
        #expect(budget.isPaused(at: .seconds(35)))
    }

    @Test func lateSuccessesAreNotEvidence() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 100, largestCost: 10), slots: 100)
        core.exchange(throttled, at: .zero)
        // Enough cost to pass a step, all of it admitted before the step starts at 31 s.
        let ids = (0 ..< 12).map { _ in core.add(request(cost: 4), at: .seconds(30)) }
        #expect(core.admitted(at: .seconds(30)) == ids)
        _ = core.advance(to: .seconds(31))

        ids.forEach { core.finish($0, .success, at: .seconds(47)) }
        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 6.25)
        #expect(budget.provenRate == 5)
    }

    // MARK: - Steps

    @Test func theRateReturnsWithAFullQueue() throws {
        var throttledOnce = false
        let simulation = simulate(
            .known(perSecond: 10, burst: 1),
            [Source(request(), .backlog(50), latency: 0.1 ... 0.3)],
            for: .seconds(120)
        ) { _, _ in
            defer { throttledOnce = true }
            return throttledOnce ? .success : .quota(.rate(scope))
        }

        let budget = try #require(simulation.scheduler.budget(scope))
        #expect(budget.rate == 10)
        #expect(!budget.isThrottled)
    }

    @Test func theRateSettlesBelowTheServersRealLimit() throws {
        // The server allows 7/s; the policy believes 10/s.
        var recent: [Duration] = []
        var refusals = 0
        let simulation = simulate(
            .known(perSecond: 10, burst: 1),
            [Source(request(), .backlog(20), latency: 0.1 ... 0.1)],
            for: .hours(2)
        ) { _, now in
            recent.removeAll { now - $0 > .seconds(10) }

            guard recent.count < 70 else {
                refusals += 1
                return .quota(.rate(scope))
            }

            recent.append(now)
            return .success
        }

        let proven = try #require(simulation.scheduler.budget(scope)).provenRate
        #expect((5 ... 7).contains(proven))
        // Trials back off to one per ten minutes, each refused once or twice.
        #expect(refusals < 60)
    }

    @Test func evidenceIsMeasuredInCost() throws {
        // Three replies of 60 units outweigh sixty of 2: both must carry 90% of the trial budget.
        for costs in [[60.0], [2.0], [2.0, 20.0, 60.0]] {
            var isFirst = true
            let simulation = simulate(
                .known(perSecond: 10, burst: 100, largestCost: 60),
                [Source(request(), .backlog(40), costs: costs, latency: 0.1 ... 0.2)],
                for: .seconds(1200)
            ) { _, _ in
                defer { isFirst = false }
                return isFirst ? .quota(.rate(scope)) : .success
            }

            #expect(try #require(simulation.scheduler.budget(scope)).isThrottled == false, "\(costs)")
        }

        // Many cheap replies that use a fraction of the budget prove nothing.
        var isFirst = true
        let starts = (0 ..< 1000).map { Duration.seconds($0) }
        let simulation = simulate(
            .known(perSecond: 10, burst: 100, largestCost: 60),
            [Source(request(), .times(starts), costs: [2], latency: 0.1 ... 0.2)],
            for: .seconds(1000)
        ) { _, _ in
            defer { isFirst = false }
            return isFirst ? .quota(.rate(scope)) : .success
        }

        #expect(try #require(simulation.scheduler.budget(scope)).provenRate == 5)
    }

    @Test func aFailedStepReturnsToTheProvenRateAndWaitsTwiceAsLong() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 1))
        core.exchange(throttled, at: .zero)
        _ = core.advance(to: .seconds(31))
        #expect(try #require(core.budget(scope)).step != nil)

        core.exchange(throttled, at: .seconds(40))
        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 5)
        #expect(budget.step == nil)
        #expect(budget.stepDue == .seconds(101))
    }

    @Test func slotLimitedStepsReturnToSlotsOnlyAdmission() throws {
        // Six slots and 1 s replies carry 6/s of the 10/s on trial.
        var core = cutToEight()
        let slots: EndpointId = "slots"
        core.configure(slots, EndpointPolicy(slots: 6))
        var simulation = Simulation(
            scheduler: core,
            sources: [Source(request(endpoint: slots), .backlog(20), latency: 0.95 ... 1.05)]
        )

        simulation.run(from: .seconds(2), until: .seconds(30))
        #expect(try #require(simulation.scheduler.budget(scope)).rate == 8)
        simulation.resume(until: .seconds(48))
        let passedOnce = try #require(simulation.scheduler.budget(scope))
        #expect(passedOnce.rate == 12.5)
        #expect(passedOnce.provenRate == 8)
        simulation.resume(until: .seconds(64))
        #expect(try #require(simulation.scheduler.budget(scope)).rate == nil)
    }

    @Test func aStepLimitedBySlotsAndRateStillPasses() throws {
        // Replies alternate between phases that fill the slots and phases that don't.
        let phase: (Duration) -> Bool = { Int($0 / .seconds(5)) % 2 == 0 }
        var core = cutToEight()
        let slots: EndpointId = "slots"
        core.configure(slots, EndpointPolicy(slots: 6))
        var pending: [(end: Duration, id: RequestId)] = []
        var highest = 0.0
        var time = Duration.seconds(2)

        for _ in 0 ..< 12000 {
            time += .milliseconds(10)
            pending.filter { $0.end <= time }.forEach { core.finish($0.id, .success, at: time) }
            pending.removeAll { $0.end <= time }

            while core.waitingCount < 10 {
                _ = core.add(request(endpoint: slots), at: time)
            }

            let latency = phase(time) ? Duration.seconds(1.5) : .seconds(0.1)
            pending += core.admitted(at: time).map { (time + latency, $0) }
            highest = max(highest, core.budget(scope)?.rate ?? .infinity)
        }

        #expect(highest > 10)
    }

    @Test func lowDemandNeitherPassesNorFailsAStep() throws {
        var core = cutToEight()

        for second in stride(from: 35, to: 900, by: 1) {
            core.exchange(.success, at: .seconds(second))
        }

        let budget = try #require(core.budget(scope))
        #expect(budget.rate == 10)
        #expect(budget.provenRate == 8)
        #expect(budget.step != nil)
    }

    @Test func demandAfterAQuietSpellStillPassesAStep() throws {
        var isFirst = true
        let trickle = (0 ..< 900).map { Duration.seconds($0) }
        let rush = (0 ..< 3000).map { Duration.seconds(900 + Double($0) * 0.02) }
        let simulation = simulate(
            .known(perSecond: 10, burst: 1),
            [Source(request(), .times(trickle + rush), latency: 0.1 ... 0.2)],
            for: .seconds(1150)
        ) { _, _ in
            defer { isFirst = false }
            return isFirst ? .quota(.rate(scope)) : .success
        }

        #expect(try #require(simulation.scheduler.budget(scope)).isThrottled == false)
    }

    @Test func oneQuotaErrorFailsASlotLimitedStep() throws {
        var core = cutToEight()
        let slots: EndpointId = "slots"
        core.configure(slots, EndpointPolicy(slots: 6))
        var hasRefused = false
        var simulation = Simulation(
            scheduler: core,
            sources: [Source(request(endpoint: slots), .backlog(20), latency: 0.95 ... 1.05)]
        ) { _, now in
            guard now > .seconds(40), !hasRefused else {
                return .success
            }

            hasRefused = true
            return .quota(.rate(scope))
        }

        simulation.run(from: .seconds(2), until: .seconds(60))
        let budget = try #require(simulation.scheduler.budget(scope))
        #expect(budget.rate == 8)
        #expect(budget.step == nil)
    }

    // MARK: - The floor

    @Test func endless429sAtTheFloorNeverBecomeExhaustion() throws {
        var core = SchedulerCore.make(.known(perSecond: 0.5, burst: 1))
        core.configure("month", PeriodPolicy())
        var pauses: [Duration] = []
        var time = Duration.zero

        for _ in 0 ..< 12 {
            core.exchange(.quota(.rate(scope)), at: time)
            let budget = try #require(core.budget(scope))
            pauses.append(budget.pausedUntil - time)
            time = budget.pausedUntil + .seconds(16)
        }

        // Three cuts reach the floor; then the pause doubles up to ten minutes.
        #expect(pauses.map(\.inSeconds) == [1, 1, 1, 30, 60, 120, 240, 480, 600, 600, 600, 600])
        #expect(try #require(core.budget(scope)).rate == 0.0625)
        #expect(try #require(core.period("month")).pausedUntil == nil)
    }

    @Test func aSuccessAtTheFloorResetsThePause() throws {
        var core = SchedulerCore.make(.adaptive(floor: 1))
        core.exchange(throttled, at: .zero)
        core.exchange(throttled, at: .seconds(10))
        core.exchange(throttled, at: .seconds(50))
        #expect(try #require(core.budget(scope)).pausedUntil == .seconds(110))

        core.exchange(.success, at: .seconds(120))
        core.exchange(throttled, at: .seconds(130))
        #expect(try #require(core.budget(scope)).pausedUntil == .seconds(160))
    }

    @Test func recognizedExhaustionPausesAtOnceWithoutACut() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        let id = core.add(request(periods: ["day"]), at: .zero)
        _ = core.admitted(at: .zero)
        core.finish(id, .quota(.period("day", end: .after(.hours(5)))), at: .zero)

        #expect(try #require(core.budget(scope)).rate == 10)
        let waiting = core.add(request(periods: ["day"]), at: .seconds(1))
        #expect(core.admitted(at: .hours(4.9)).isEmpty)
        #expect(core.admitted(at: .hours(5.1)) == [waiting])
    }
}
