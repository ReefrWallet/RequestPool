import Foundation
import RequestPoolSimulation
import Testing
@testable import RequestPool

/// Cases found in review of the prototype.
struct ReviewRegressionTests {
    private let start = Date(timeIntervalSince1970: 1_797_336_000)

    // MARK: - Wait limits

    @Test func anOverdueRequestIsNotSentWhenASlotOpens() {
        var core = SchedulerCore.make(.adaptive(), slots: 1)
        let running = core.add(request(), at: .zero)
        #expect(core.admitted(at: .zero) == [running])
        let overdue = core.add(request(), at: .zero, waitLimit: .seconds(5))

        core.finish(running, .success, at: .seconds(6))
        let decisions = core.advance(to: .seconds(6))
        #expect(decisions.admitted.isEmpty)
        #expect(decisions.failed == [.init(id: overdue, reason: .queueTimeout)])
    }

    @Test func aRequestIsStillSentAtItsDeadline() {
        var core = SchedulerCore.make(.adaptive(), slots: 1)
        let running = core.add(request(), at: .zero)
        _ = core.advance(to: .zero)
        let waiting = core.add(request(), at: .zero, waitLimit: .seconds(5))

        core.finish(running, .success, at: .seconds(5))
        #expect(core.admitted(at: .seconds(5)) == [waiting])
    }

    @Test func noPatienceStillGetsOneAttemptOnARealClock() async throws {
        let scheduler = RequestScheduler(clock: ContinuousClock())

        for value in 0 ..< 200 {
            let result = try await scheduler.perform(request(), waitLimit: .zero) {
                Attempt(.success, .success(value))
            }
            #expect(result == value)
        }
    }

    // MARK: - Saved state

    @Test func savingKeepsPausesOfProvidersNotUsedYet() {
        var first = SchedulerCore(epoch: start)
        first.configure("a", .known(perSecond: 10, burst: 10))
        let id = first.add(request(scope: "a", periods: ["ban"]), at: .zero)
        _ = first.advance(to: .zero)
        first.finish(id, .quota(.rate("a", end: .after(.hours(3)))), at: .zero)
        let banned = first.add(request(scope: "b", periods: ["ban"]), at: .zero)
        _ = first.advance(to: .zero)
        first.finish(banned, .quota(.period("ban", end: .after(.hours(3)))), at: .zero)

        // The second launch uses another provider only, and saves.
        var second = SchedulerCore(epoch: start.addingTimeInterval(3_600))
        second.restore(first.snapshot)
        second.configure("other", PeriodPolicy(allowance: .init(credits: 10, per: .month)))

        var third = SchedulerCore(epoch: start.addingTimeInterval(7_200))
        third.restore(second.snapshot)
        let paused = third.add(request(scope: "a"), at: .zero)
        let stillBanned = third.add(request(scope: "c", periods: ["ban"]), at: .zero)
        #expect(third.admitted(at: .hours(0.99)).isEmpty)
        #expect(Set(third.admitted(at: .hours(1.01))) == [paused, stillBanned])
    }

    @Test func savingDropsPausesThatEnded() {
        var first = SchedulerCore(epoch: start)
        first.configure("a", .known(perSecond: 10, burst: 10))
        let id = first.add(request(scope: "a"), at: .zero)
        _ = first.advance(to: .zero)
        first.finish(id, .quota(.rate("a", end: .after(.hours(1)))), at: .zero)

        var second = SchedulerCore(epoch: start.addingTimeInterval(7_200))
        second.restore(first.snapshot)
        #expect(second.snapshot == SchedulerSnapshot())
    }

    // MARK: - Ban probes

    private let time = Duration.hours(1) + .seconds(1)

    /// A scope banned at t = 0 whose first probe, at one hour, is already running.
    private func probing() -> (core: SchedulerCore, probe: RequestId) {
        var core = SchedulerCore(epoch: start)
        let id = core.add(request(periods: ["ban"]), at: .zero)
        _ = core.advance(to: .zero)
        core.finish(id, .quota(.period("ban")), at: .zero)
        let probe = core.add(request(periods: ["ban"]), at: .zero)
        precondition(core.admitted(at: time) == [probe])
        return (core, probe)
    }

    @Test(arguments: [
        AttemptOutcome.lost,
        .failed,
        .unavailable(retryAfter: nil),
        .quota(.rate(scope, end: .after(.seconds(1))))
    ])
    func anInconclusiveProbeStartsAnotherCooldown(outcome: AttemptOutcome) {
        var (core, probe) = probing()
        core.finish(probe, outcome, at: time)
        let next = core.add(request(periods: ["ban"]), at: time)
        #expect(core.admitted(at: time + .hours(0.99)).isEmpty)
        #expect(core.admitted(at: time + .hours(1.01)) == [next])
    }

    @Test func aProbeCancelledBeforeDispatchReleasesItsPlace() {
        var (core, probe) = probing()
        let next = core.add(request(periods: ["ban"]), at: time)
        #expect(core.admitted(at: time).isEmpty)
        core.withdraw(probe, at: time)
        #expect(core.admitted(at: time) == [next])
    }

    @Test func aRefusedProbeStillDoublesTheCooldown() {
        var (core, probe) = probing()
        core.finish(probe, .quota(.period("ban")), at: time)
        let next = core.add(request(periods: ["ban"]), at: time)
        #expect(core.admitted(at: time + .hours(1.99)).isEmpty)
        #expect(core.admitted(at: time + .hours(2.01)) == [next])
    }

    @Test func aStreamProbeSucceedsWithItsFirstMessage() {
        var core = SchedulerCore(epoch: start)
        let id = core.add(request(periods: ["ban"]), at: .zero)
        _ = core.advance(to: .zero)
        core.finish(id, .quota(.period("ban")), at: .zero)
        let probe = core.add(request(periods: ["ban"], kind: .stream), at: .zero)
        #expect(core.admitted(at: time) == [probe])

        let next = core.add(request(periods: ["ban"]), at: time)
        core.streamOpened(probe, at: time + .seconds(1))
        #expect(core.admitted(at: time + .seconds(1)) == [next])
    }

    // MARK: - Shared buckets

    @Test func criticalWorkWithoutASlotDoesNotIdleASharedBucket() {
        var core = SchedulerCore()
        core.configure("full", EndpointPolicy(slots: 1, criticalSlots: 0))
        core.configure(scope, .known(perSecond: 1, burst: 1))
        let running = core.add(request(endpoint: "full"), at: .zero)
        #expect(core.admitted(at: .zero) == [running])

        _ = core.add(request(.critical, endpoint: "full"), at: .zero)
        let weighted = core.add(request(endpoint: "free"), at: .zero)
        #expect(core.admitted(at: .seconds(1.001)) == [weighted])
    }

    /// The same for a held request: it can't start, so nobody should wait for its budget.
    @Test func aHeldRequestWithoutASlotDoesNotIdleTheBucket() {
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy(slots: 1))
        core.configure(scope, .known(perSecond: 1, burst: 1))
        let slow = core.add(request(), at: .zero)
        #expect(core.admitted(at: .zero) == [slow])
        let held = core.add(request(.balances), at: .zero)
        var time = Duration.seconds(1.001)

        for _ in 0 ..< 10 {
            let id = core.add(request(.critical), at: time)
            #expect(core.admitted(at: time) == [id])
            core.finish(id, .success, at: time)
            time += .seconds(1.001)
        }

        // Once a slot frees, the held request comes first again.
        core.finish(slow, .success, at: time - .seconds(0.5))
        _ = core.add(request(.critical), at: time - .seconds(0.5))
        #expect(core.admitted(at: time) == [held])
    }
}
