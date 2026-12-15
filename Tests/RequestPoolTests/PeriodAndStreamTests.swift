import Foundation
@testable import RequestPool
import Testing

/// 2026-12-15 12:00:00 UTC.
private let noon = Date(timeIntervalSince1970: 1_797_336_000)

struct PeriodTests {
    private let month: ScopeId = "month"

    private func monthlyCore(spent: Int = 0, at date: Date = noon) -> SchedulerCore {
        var core = SchedulerCore(epoch: date)
        core.configure(node, EndpointPolicy(slots: 100))
        core.configure(month, PeriodPolicy(allowance: .init(credits: 10000, per: .month)))
        core.reconcile(month, spent: spent, at: .zero)
        return core
    }

    private func call() -> ScheduledRequest {
        request(periods: [month])
    }

    // MARK: - Pause limits

    @Test func aPauseBeyondTheLimitFailsRequestsAtOnce() throws {
        var core = monthlyCore()
        var patient = call()
        patient.pauseLimit = .seconds(30)
        var impatient = call()
        impatient.pauseLimit = .seconds(5)

        core.exchange(.quota(.rate(scope, end: .after(.seconds(10)))), at: .zero)
        let ids = (core.add(impatient, at: .zero), core.add(patient, at: .zero))

        let failed = core.advance(to: .zero).failed
        #expect(failed.map(\.id) == [ids.0])
        #expect(failed.first?.reason == .paused(scope, resumesAt: noon.addingTimeInterval(10)))
        #expect(core.admitted(at: .seconds(10)) == [ids.1])
    }

    @Test func aPauseThatBeginsWhileWaitingAlsoFailsRequests() throws {
        var core = monthlyCore()
        core.configure(scope, .known(perSecond: 0.5, burst: 1))
        let running = core.add(call(), at: .zero)
        #expect(core.admitted(at: .zero) == [running])

        var waiting = call()
        waiting.pauseLimit = .zero
        let id = core.add(waiting, at: .zero)
        // Short of budget is not a pause.
        #expect(core.advance(to: .zero).failed.isEmpty)

        core.finish(running, .quota(.period(month)), at: .seconds(1))
        #expect(core.advance(to: .seconds(1)).failed.map(\.id) == [id])
    }

    // MARK: - Credits

    @Test func concurrentRequestsNeverOvershootTheAllowance() throws {
        var core = monthlyCore(spent: 9999)
        let ids = (0 ..< 6).map { _ in core.add(call(), at: .zero) }
        #expect(core.admitted(at: .zero) == [ids[0]])

        core.finish(ids[0], .success, at: .seconds(1))
        #expect(core.admitted(at: .seconds(1)).isEmpty)
        #expect(try #require(core.period(month)?.usage).spent == 10000)
    }

    @Test func aDefiniteFailureReleasesItsCredit() throws {
        for outcome in [AttemptOutcome.failed, .unavailable(retryAfter: nil)] {
            var core = monthlyCore(spent: 9999)
            let ids = (0 ..< 2).map { _ in core.add(call(), at: .zero) }
            #expect(core.admitted(at: .zero) == [ids[0]])
            core.finish(ids[0], outcome, at: .seconds(1))
            #expect(core.admitted(at: .seconds(1)) == [ids[1]])
        }
    }

    @Test func aLostReplyKeepsItsCreditUntilReconciled() throws {
        var core = monthlyCore(spent: 9999)
        let ids = (0 ..< 2).map { _ in core.add(call(), at: .zero) }
        #expect(core.admitted(at: .zero) == [ids[0]])
        core.finish(ids[0], .lost, at: .seconds(1))
        #expect(core.admitted(at: .seconds(1)).isEmpty)

        core.reconcile(month, spent: 9999, at: .seconds(2))
        #expect(core.admitted(at: .seconds(2)) == [ids[1]])
    }

    @Test func reconcilingWaitsForCallsInFlight() throws {
        var core = monthlyCore()
        let id = core.add(call(), at: .zero)
        #expect(core.admitted(at: .zero) == [id])

        let isEarly = core.reconcile(month, spent: 50, at: .zero)
        #expect(!isEarly)
        core.finish(id, .success, at: .seconds(1))
        let isApplied = core.reconcile(month, spent: 50, at: .seconds(1))
        #expect(isApplied)
        #expect(try #require(core.period(month)?.usage).spent == 50)
    }

    @Test func aNewMonthStartsAFreshAllowance() throws {
        // One minute before 2027 starts, UTC.
        var core = monthlyCore(spent: 9999, at: Date(timeIntervalSince1970: 1_798_761_540))
        let ids = (0 ..< 3).map { _ in core.add(call(), at: .zero) }
        #expect(core.admitted(at: .zero) == [ids[0]])
        #expect(core.admitted(at: .seconds(59)).isEmpty)

        // The old month's call is still running: it belongs to December.
        #expect(core.admitted(at: .seconds(61)) == [ids[1], ids[2]])
        core.finish(ids[0], .success, at: .seconds(62))
        let usage = try #require(core.period(month)?.usage)
        #expect(usage.spent == 0)
        #expect(usage.reserved == 2)
    }

    @Test func aSpentAllowanceWakesAtTheEndOfTheMonth() throws {
        var core = monthlyCore(spent: 10000, at: Date(timeIntervalSince1970: 1_798_761_540))
        let id = core.add(call(), at: .zero)
        #expect(core.admitted(at: .zero).isEmpty)
        let wake = try #require(core.nextWake())
        #expect(abs(wake.inSeconds - 60) < 0.01)
        #expect(core.admitted(at: wake) == [id])
    }

    @Test func aCallInFlightAtRelaunchCountsAsSpent() throws {
        var core = monthlyCore(spent: 9998)
        let id = core.add(call(), at: .zero)
        #expect(core.admitted(at: .zero) == [id])
        let data = try JSONEncoder().encode(core.snapshot)

        var relaunched = SchedulerCore(epoch: noon.addingTimeInterval(60))
        relaunched.restore(try JSONDecoder().decode(SchedulerSnapshot.self, from: data))
        relaunched.configure(month, PeriodPolicy(allowance: .init(credits: 10000, per: .month)))
        #expect(try #require(relaunched.period(month)?.usage).spent == 9999)

        let ids = (0 ..< 2).map { _ in relaunched.add(call(), at: .zero) }
        #expect(relaunched.admitted(at: .zero) == [ids[0]])
    }

    // MARK: - Exhaustion

    @Test func dailyExhaustionBlocksOnlyItsProjectAndKeepsTheRate() throws {
        var core = SchedulerCore(epoch: noon)
        core.configure("ip", .known(perSecond: 8, burst: 100))
        let first = core.add(request(scope: "ip", periods: ["project-a"]), at: .zero)
        #expect(core.admitted(at: .zero) == [first])
        let midnight = noon.addingTimeInterval(12 * 3600)
        core.finish(first, .quota(.period("project-a", end: .at(midnight))), at: .zero)

        let blocked = core.add(request(scope: "ip", periods: ["project-a"]), at: .seconds(1))
        let other = core.add(request(scope: "ip", periods: ["project-b"]), at: .seconds(1))
        #expect(core.admitted(at: .seconds(1)) == [other])
        #expect(try #require(core.budget("ip")).rate == 8)
        #expect(core.admitted(at: .hours(12) + .seconds(1)) == [blocked])
    }

    @Test func anUnknownEndIsTriedOneRequestAtATime() throws {
        var core = SchedulerCore(epoch: noon)
        core.configure(node, EndpointPolicy(slots: 100))
        let first = core.add(request(periods: ["ban"]), at: .zero)
        let late = core.add(request(periods: ["ban"]), at: .zero)
        #expect(core.admitted(at: .zero) == [first, late])
        core.finish(first, .quota(.period("ban")), at: .seconds(1))
        // Sent before the ban was known: no news.
        core.finish(late, .quota(.period("ban")), at: .seconds(2))

        (0 ..< 8).forEach { _ in _ = core.add(request(periods: ["ban"]), at: .seconds(3)) }
        var time = Duration.seconds(1)
        var gaps: [Double] = []

        for _ in 0 ..< 7 {
            _ = core.advance(to: max(time, .seconds(3)))
            let wake = try #require(core.nextWake())
            gaps.append(((wake - time).inSeconds / 3600).rounded())
            let trial = core.admitted(at: wake)
            #expect(trial.count == 1)
            core.finish(trial[0], .quota(.period("ban")), at: wake)
            time = wake
        }

        #expect(gaps == [1, 2, 4, 8, 16, 24, 24])

        // The first success ends it for everyone.
        _ = core.advance(to: time)
        let wake = try #require(core.nextWake())
        let trial = core.admitted(at: wake)
        (0 ..< 2).forEach { _ in _ = core.add(request(periods: ["ban"]), at: wake) }
        #expect(core.admitted(at: wake).isEmpty)
        core.finish(try #require(trial.first), .success, at: wake)
        #expect(core.admitted(at: wake).count == 2)
    }

    // MARK: - Pauses

    @Test func theCallerGivesUpWhileThePauseContinues() throws {
        var core = SchedulerCore(epoch: noon)
        core.configure(scope, .known(perSecond: 10, burst: 10))
        core.exchange(.quota(.rate(scope, end: .after(.hours(2)))), at: .zero)
        let id = core.add(request(), at: .zero, waitLimit: .seconds(60))
        #expect(core.advance(to: .seconds(59)).failed.isEmpty)
        #expect(core.nextWake() == .seconds(60))

        let failure = try #require(core.advance(to: .seconds(60)).failed.first)
        #expect(failure == .init(id: id, reason: .paused(scope, resumesAt: noon.addingTimeInterval(7200))))

        let next = core.add(request(), at: .seconds(61))
        #expect(core.admitted(at: .hours(1.99)).isEmpty)
        #expect(core.admitted(at: .hours(2.01)) == [next])
    }

    @Test func noPatienceFailsAtOnceOnAPausedScope() throws {
        var core = SchedulerCore(epoch: noon)
        core.configure(scope, .known(perSecond: 10, burst: 10))
        let ready = core.add(request(), at: .zero, waitLimit: .zero)
        #expect(core.advance(to: .zero).admitted.map(\.id) == [ready])
        core.finish(ready, .quota(.rate(scope, end: .after(.seconds(30)))), at: .zero)

        _ = core.add(request(), at: .zero, waitLimit: .zero)
        let failure = try #require(core.advance(to: .zero).failed.first)
        #expect(failure.reason == .paused(scope, resumesAt: noon.addingTimeInterval(30)))
    }

    @Test func longPausesSurviveARelaunch() throws {
        var core = SchedulerCore(epoch: noon)
        core.configure("long", .known(perSecond: 10, burst: 10))
        core.configure("short", .known(perSecond: 10, burst: 10))

        for (name, pause) in [("long", Duration.hours(2)), ("short", .seconds(30))] {
            let id = core.add(request(scope: ScopeId(name)), at: .zero)
            #expect(core.admitted(at: .zero) == [id])
            core.finish(id, .quota(.rate(ScopeId(name), end: .after(pause))), at: .zero)
        }

        var relaunched = SchedulerCore(epoch: noon.addingTimeInterval(3600))
        relaunched.restore(core.snapshot)
        let long = relaunched.add(request(scope: "long"), at: .zero)
        let short = relaunched.add(request(scope: "short"), at: .zero)
        #expect(relaunched.admitted(at: .zero) == [short])
        #expect(relaunched.admitted(at: .hours(0.99)).isEmpty)
        #expect(relaunched.admitted(at: .hours(1.01)) == [long])
    }

    @Test func aScopeIdNeverContainsItsSecret() {
        let id = ScopeId("etherscan", secret: "top-secret-key")
        #expect(!id.value.contains("secret"))
        #expect(id == ScopeId("etherscan", secret: "top-secret-key"))
        #expect(id != ScopeId("etherscan", secret: "another-key"))
    }
}

struct StreamTests {
    private func stream(_ endpoint: EndpointId = node) -> ScheduledRequest {
        request(.polling, endpoint: endpoint, kind: .stream)
    }

    @Test func streamsUseNoRequestSlots() {
        var core = SchedulerCore.make(.adaptive(), slots: 2)
        let streams = (0 ..< 2).map { _ in core.add(stream(), at: .zero) }
        let requests = (0 ..< 2).map { _ in core.add(request(), at: .zero) }
        #expect(Set(core.admitted(at: .zero)) == Set(streams + requests))
        #expect(core.slotsInUse(node) == (2, 0))
    }

    @Test func openingAndOpenStreamsHaveTheirOwnLimits() {
        var core = SchedulerCore()
        core.configure(node, EndpointPolicy(openingStreams: 2, openStreams: 3))
        let streams = (0 ..< 3).map { _ in core.add(stream(), at: .zero) }
        #expect(core.admitted(at: .zero) == Array(streams.prefix(2)))
        #expect(core.enqueue(stream(), at: .zero) == .failure(.streamLimit))

        core.streamOpened(streams[0], at: .seconds(1))
        #expect(core.admitted(at: .seconds(1)) == [streams[2]])
        core.finish(streams[0], .success, at: .seconds(2))
        _ = core.add(stream(), at: .seconds(2))
        #expect(core.enqueue(stream(), at: .seconds(2)) == .failure(.streamLimit))
    }

    @Test func openingAStreamCostsOneUnit() throws {
        var core = SchedulerCore.make(.known(perSecond: 1, burst: 5))
        _ = core.add(stream(), at: .zero)
        _ = core.advance(to: .zero)
        #expect(try #require(core.budget(scope)).tokens == 4)
    }

    @Test func aQuotaErrorOnAnOpenStreamPausesTheScope() throws {
        var core = SchedulerCore.make(.known(perSecond: 10, burst: 10))
        let id = core.add(stream(), at: .zero)
        _ = core.advance(to: .zero)
        core.streamOpened(id, at: .seconds(1))
        core.finish(id, .quota(.rate(scope, end: .after(.seconds(30)))), at: .hours(3))

        let budget = try #require(core.budget(scope))
        #expect(budget.isPaused(at: .hours(3) + .seconds(29)))
        #expect(budget.rate == 5)
    }
}
