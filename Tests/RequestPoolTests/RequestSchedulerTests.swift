import Foundation
@testable import RequestPool
import Synchronization
import Testing

private struct ServerError: Error, Equatable {}

/// Counts what reached the transport and answers with a script.
private final class FakeServer: Sendable {
    private let calls = Mutex(0)
    private let script: [AttemptOutcome]

    init(_ script: [AttemptOutcome] = []) {
        self.script = script
    }

    var callCount: Int {
        calls.withLock { $0 }
    }

    func answer() -> Attempt<Int> {
        let index = calls.withLock {
            $0 += 1
            return $0 - 1
        }

        let outcome = index < script.count ? script[index] : .success
        return Attempt(outcome, outcome == .success ? .success(index) : .failure(ServerError()))
    }
}

private final class MemoryStore: SchedulerStore {
    private let saved = Mutex<SchedulerSnapshot?>(nil)

    func load() -> SchedulerSnapshot? {
        saved.withLock { $0 }
    }

    func save(_ snapshot: SchedulerSnapshot) {
        saved.withLock { $0 = snapshot }
    }
}

struct RequestSchedulerTests {
    private let clock = ManualClock()
    private let throttled = AttemptOutcome.quota(.rate(scope, end: .after(.seconds(5))))

    private func scheduler(
        _ policy: RatePolicy = .known(perSecond: 10, burst: 10),
        slots: Int = 6,
        store: MemoryStore? = nil,
        willDispatch: (@Sendable () async -> Void)? = nil
    ) async -> RequestScheduler<ManualClock> {
        let start = clock.now
        let scheduler = RequestScheduler(
            clock: clock,
            store: store,
            date: { [clock] in
                Date(timeIntervalSince1970: 1_797_336_000 + start.duration(to: clock.now).inSeconds)
            },
            willDispatch: willDispatch
        )

        await scheduler.configure(node, EndpointPolicy(slots: slots))
        await scheduler.configure(scope, policy)
        return scheduler
    }

    private func isWaiting(_ scheduler: RequestScheduler<ManualClock>, _ count: Int = 1) async -> Bool {
        await eventually { await scheduler.state.waitingCount == count }
    }

    // MARK: - Pacing

    @Test func requestsArePacedByTheRate() async throws {
        let scheduler = await scheduler(.known(perSecond: 2, burst: 1))
        let server = FakeServer()
        let tasks = (0 ..< 3).map { _ in
            Task { try await scheduler.perform(request()) { server.answer() } }
        }

        #expect(await isWaiting(scheduler, 2))
        #expect(await eventually { server.callCount == 1 })
        clock.advance(by: .milliseconds(499))
        #expect(await isWaiting(scheduler, 2))
        clock.advance(by: .milliseconds(2))
        #expect(await eventually { server.callCount == 2 })
        clock.advance(by: .milliseconds(501))

        for task in tasks {
            _ = try await task.value
        }
    }

    @Test func requestsWaitForASlot() async throws {
        let scheduler = await scheduler(slots: 1)
        let server = FakeServer()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let first = Task {
            try await scheduler.perform(request()) {
                for await _ in gate {}
                return server.answer()
            }
        }
        #expect(await eventually { await scheduler.state.slotsInUse(node).ordinary == 1 })

        let second = Task { try await scheduler.perform(request()) { server.answer() } }
        #expect(await isWaiting(scheduler))
        open.finish()
        #expect(try await first.value == 0)
        #expect(try await second.value == 1)
    }

    // MARK: - Replay

    @Test func aReadIsReplayedAfterThePause() async throws {
        let scheduler = await scheduler()
        let server = FakeServer([throttled])
        let task = Task { try await scheduler.perform(request(), replay: .reads) { server.answer() } }
        #expect(await isWaiting(scheduler))
        #expect(server.callCount == 1)

        clock.advance(by: .seconds(6))
        #expect(try await task.value == 1)
    }

    @Test func nothingIsReplayedByDefault() async throws {
        let scheduler = await scheduler()
        let server = FakeServer([throttled])
        await #expect(throws: ServerError.self) {
            _ = try await scheduler.perform(request()) { server.answer() }
        }
        #expect(server.callCount == 1)
    }

    @Test func exhaustionAndLostRepliesAreNeverReplayed() async throws {
        for outcome in [AttemptOutcome.lost, .failed, .quota(.period("day", end: .after(.seconds(1))))] {
            let scheduler = await scheduler()
            let server = FakeServer([outcome])
            await #expect(throws: ServerError.self) {
                _ = try await scheduler.perform(request(), replay: .reads) { server.answer() }
            }
            #expect(server.callCount == 1)
        }
    }

    @Test func replaysStopAtTheLimit() async throws {
        let scheduler = await scheduler(.known(perSecond: 10, burst: 10))
        let server = FakeServer(Array(repeating: .unavailable(retryAfter: .zero), count: 10))
        await #expect(throws: ServerError.self) {
            _ = try await scheduler.perform(request(), replay: .reads) { server.answer() }
        }
        #expect(server.callCount == 4)
    }

    // MARK: - Giving up

    @Test func aTimeoutBeforeTheFirstAttemptSendsNothing() async throws {
        let scheduler = await scheduler()
        _ = try? await scheduler.perform(request()) {
            Attempt<Int>(.quota(.rate(scope, end: .after(.hours(2)))), .failure(ServerError()))
        }

        let server = FakeServer()
        let task = Task { try await scheduler.perform(request(.critical)) { server.answer() } }
        #expect(await isWaiting(scheduler))
        clock.advance(by: .seconds(61))

        let resumesAt = Date(timeIntervalSince1970: 1_797_336_000 + 7200)
        await #expect(throws: RequestPoolError.notSent(.paused(scope, resumesAt: resumesAt))) {
            _ = try await task.value
        }
        #expect(server.callCount == 0)
        #expect(try #require(await scheduler.state.budget(scope)).pausedUntil == .hours(2))
    }

    @Test func aTimeoutBetweenAttemptsIsInterrupted() async throws {
        let scheduler = await scheduler()
        let server = FakeServer([.quota(.rate(scope, end: .after(.hours(2))))])
        let task = Task { try await scheduler.perform(request(), replay: .reads) { server.answer() } }
        #expect(await isWaiting(scheduler))
        clock.advance(by: .seconds(61))

        let resumesAt = Date(timeIntervalSince1970: 1_797_336_000 + 7200)
        await #expect(throws: RequestPoolError.interrupted(.paused(scope, resumesAt: resumesAt))) {
            _ = try await task.value
        }
        #expect(server.callCount == 1)
    }

    // MARK: - Cancellation

    @Test func cancellingInTheQueueSendsNothing() async throws {
        let scheduler = await scheduler(.known(perSecond: 1, burst: 1))
        let server = FakeServer()
        _ = try await scheduler.perform(request()) { server.answer() }
        let cancelled = Task { try await scheduler.perform(request(.critical)) { server.answer() } }
        #expect(await isWaiting(scheduler))
        cancelled.cancel()

        await #expect(throws: RequestPoolError.notSent(.cancelled)) {
            _ = try await cancelled.value
        }
        #expect(server.callCount == 1)
        #expect(await scheduler.state.waitingCount == 0)
    }

    @Test func aTaskCancelledBeforehandSendsNothing() async throws {
        let scheduler = await scheduler()
        let server = FakeServer()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await scheduler.perform(request()) { server.answer() }
        }

        await #expect(throws: RequestPoolError.notSent(.cancelled)) {
            _ = try await task.value
        }
        #expect(server.callCount == 0)
        #expect(await scheduler.state.slotsInUse(node).ordinary == 0)
    }

    @Test func cancellationThatBeatsDispatchSendsNothing() async throws {
        let store = MemoryStore()
        let scheduler = await scheduler(store: store) {
            // Admitted, but not yet handed to the transport.
            withUnsafeCurrentTask { $0?.cancel() }
        }

        await scheduler.configure("month", PeriodPolicy(allowance: .init(credits: 10, per: .month)))
        let server = FakeServer()
        let task = Task {
            try await scheduler.perform(request(.critical, periods: ["month"])) { server.answer() }
        }

        await #expect(throws: RequestPoolError.notSent(.cancelled)) {
            _ = try await task.value
        }
        #expect(server.callCount == 0)

        // Slot, budget and credit are all returned.
        let state = await scheduler.state
        #expect(state.slotsInUse(node).ordinary == 0)
        #expect(state.budget(scope)?.tokens == 10)
        #expect(state.period("month")?.usage?.reserved == 0)
        #expect(state.period("month")?.usage?.spent == 0)
    }

    @Test func dispatchThatBeatsCancellationIsNeverReportedAsNotSent() async throws {
        let scheduler = await scheduler()
        let server = FakeServer([.lost])
        let task = Task {
            try await scheduler.perform(request(.critical)) {
                // The transport has the request; the reply never comes.
                withUnsafeCurrentTask { $0?.cancel() }
                return server.answer()
            }
        }

        await #expect(throws: ServerError.self) {
            _ = try await task.value
        }
        #expect(server.callCount == 1)
    }

    @Test func cancellingBetweenAttemptsIsInterrupted() async throws {
        let scheduler = await scheduler()
        let server = FakeServer([throttled])
        let task = Task { try await scheduler.perform(request(.critical), replay: .reads) { server.answer() } }
        #expect(await isWaiting(scheduler))
        task.cancel()

        await #expect(throws: RequestPoolError.interrupted(.cancelled)) {
            _ = try await task.value
        }
        #expect(server.callCount == 1)
    }

    /// Cancels at arbitrary moments; whichever side wins, the report must match what the server saw.
    @Test func theReportAlwaysMatchesWhatWasSent() async throws {
        let scheduler = await scheduler(.adaptive(), slots: 4)
        var notSent = 0

        for round in 0 ..< 300 {
            let server = FakeServer()
            let task = Task { try await scheduler.perform(request(.critical)) { server.answer() } }

            for _ in 0 ..< round % 12 {
                await Task.yield()
            }

            task.cancel()

            do {
                _ = try await task.value
                #expect(server.callCount == 1)
            } catch {
                #expect(error as? RequestPoolError == .notSent(.cancelled))
                #expect(server.callCount == 0)
                notSent += 1
            }
        }

        #expect(notSent > 0)
        #expect(await scheduler.state.slotsInUse(node) == (0, 0))
    }

    // MARK: - Persistence

    @Test func aCreditIsSavedBeforeItsRequestIsSent() async throws {
        let store = MemoryStore()
        let scheduler = await scheduler(store: store)
        await scheduler.configure("month", PeriodPolicy(allowance: .init(credits: 10, per: .month)))

        let reserved = try await scheduler.perform(request(periods: ["month"])) {
            Attempt(.success, .success(store.load()?.periods["month"]?.usage?.reserved))
        }
        #expect(reserved == 1)
        #expect(store.load()?.periods["month"]?.usage?.spent == 1)
    }

    @Test func aPauseIsRestoredAtLaunch() async throws {
        let store = MemoryStore()
        let first = await scheduler(store: store)
        _ = try? await first.perform(request()) {
            Attempt<Int>(.quota(.rate(scope, end: .after(.hours(2)))), .failure(ServerError()))
        }

        clock.advance(by: .hours(1))
        let second = await scheduler(store: store)
        await #expect(throws: RequestPoolError.self) {
            _ = try await second.perform(request(), waitLimit: .zero) { Attempt(.success, .success(0)) }
        }
        #expect(try #require(await second.state.budget(scope)).isPaused(at: .hours(0.9)))
    }
}
