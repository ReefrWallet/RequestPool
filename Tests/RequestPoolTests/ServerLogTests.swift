import Foundation
import RequestPoolTestServer
import Synchronization
import Testing
@testable import RequestPool

/// Real requests against a server that enforces limits. Checks order, shares and pauses in its log.
@Suite(.serialized)
struct ServerLogTests {
    private static let backfill = Priority.weighted("backfill", 1)
    private static let balances = Priority.weighted("balances", 8)

    /// Sends `count` requests at once and waits for all of them.
    private func burst(
        _ count: Int,
        on fixture: Fixture,
        _ priority: Priority = .standard,
        channel name: String = "test"
    ) async throws {
        let channel = fixture.pool.channel(name)

        try await channel.run("burst", priority: priority) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0 ..< count {
                    group.addTask {
                        _ = try await channel.send(fixture.request(), to: fixture.endpoint)
                    }
                }

                try await group.waitForAll()
            }
        }
    }

    // MARK: - Known limits

    /// Requests may bunch up on their way, so the server allows 250 ms' worth more than the policy does.
    @Test func aKnownLimitIsNeverExceeded() async throws {
        let limit = TestServer.Limit(perSecond: 50, burst: 10 + 0.25 * 50, bansAfter: 1)

        try await withServer(rate: .known(perSecond: 50, burst: 10), limits: [limit], body: { fixture in
            let clock = ContinuousClock()
            let dispatches = Mutex<[ContinuousClock.Instant]>([])
            let transport = HTTPTransport(session: fixture.pool.session)

            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0 ..< 80 {
                    group.addTask {
                        _ = try await fixture.channel.schedule(
                            fixture.endpoint,
                            cost: 1,
                            replay: .never,
                            waitLimit: .seconds(60),
                            log: nil
                        ) {
                            dispatches.withLock { $0.append(clock.now) }
                            return await transport.attempt(fixture.request(), endpoint: fixture.endpoint)
                        }
                    }
                }

                try await group.waitForAll()
            }

            let log = await fixture.server.log
            #expect(log.count == 80)
            #expect(log.allSatisfy { !$0.isRefused })

            // In every window: at most burst + rate * T, with 100 ms for waking up.
            let times = dispatches.withLock { $0.sorted() }
            let largestBurst = times.indices.flatMap { first in
                times.indices[first...].map { last in
                    Double(last - first + 1) - 50 * (times[first].duration(to: times[last]) / .seconds(1))
                }
            }.max()
            #expect(try #require(largestBurst) <= 15)
        })
    }

    @Test func slotsBoundConcurrency() async throws {
        try await withServer(handler: { _ in .ok.delayed(by: .milliseconds(20)) }, body: { fixture in
            async let weighted: Void = burst(40, on: fixture)
            async let critical: Void = burst(20, on: fixture, .critical)
            _ = try await (weighted, critical)

            let peak = await fixture.server.peakConcurrency
            #expect((7 ... 8).contains(peak), "\(peak)")
            let ordinary = await fixture.server.log.filter { $0.priority == "standard" }
            #expect(ordinary.count == 40)
        })
    }

    // MARK: - Order

    @Test func aSubmissionPassesABackfill() async throws {
        try await withServer(rate: .known(perSecond: 20, burst: 1), body: { fixture in
            async let backfill: Void = burst(30, on: fixture, Self.backfill)
            #expect(await eventually { await fixture.server.log.count >= 5 })
            try await burst(1, on: fixture, .critical, channel: "submit")
            let log = await fixture.server.log
            let index = try #require(log.firstIndex { $0.priority == "critical" })
            #expect(index <= 8, "\(index)")
            try await backfill
        })
    }

    @Test func prioritiesShareByWeightAndChannelsTakeTurns() async throws {
        try await withServer(rate: .known(perSecond: 100, burst: 1), body: { fixture in
            async let first: Void = burst(60, on: fixture, Self.backfill, channel: "a")
            async let second: Void = burst(60, on: fixture, Self.balances, channel: "b")
            async let third: Void = burst(60, on: fixture, Self.balances, channel: "c")
            _ = try await (first, second, third)

            // While all three compete: skip the start, when not everything is queued yet.
            let log = await fixture.server.log.sorted { $0.arrival < $1.arrival }[10 ..< 100]
            let backfill = log.filter { $0.priority == "backfill" }.count
            #expect((8 ... 12).contains(backfill), "\(backfill)")
            let channelB = log.filter { $0.channel == "b" }.count
            let channelC = log.filter { $0.channel == "c" }.count
            #expect(abs(channelB - channelC) <= 2, "\(channelB) \(channelC)")
        })
    }

    // MARK: - Unknown limits

    /// The client doesn't know the limit. It is refused, pauses, slows down, and gets everything through.
    @Test func anUnknownLimitIsLearnedWithoutABan() async throws {
        let limit = TestServer.Limit(perSecond: 20, burst: 10, refusal: .throttled(retryAfter: 1), bansAfter: 20)

        try await withServer(
            rate: .adaptive(floor: 5),
            limits: [limit],
            handler: { _ in .ok.delayed(by: .milliseconds(5)) },
            body: { fixture in
                try await burst(40, on: fixture)
                let log = await fixture.server.log
                #expect(log.count { $0.status == 200 } == 40)
                let refused = log.count(where: \.isRefused)
                // At most the requests already in flight when the first refusal came.
                #expect((1 ... 6).contains(refused), "\(refused)")

                // Nothing arrives during the pause.
                let refusals = log.filter(\.isRefused).map(\.finish)
                let start = try #require(refusals.max())
                let during = log.filter { $0.arrival > start + 0.05 && $0.arrival < start + 0.95 }
                #expect(during.isEmpty)
            }
        )
    }

    @Test func aBanStopsEveryRequest() async throws {
        let classifier: RequestEndpoint.Classifier = { reply in
            guard case let .http(reply) = reply, reply.status == 418 else {
                return nil
            }

            return .period("period")
        }

        try await withServer(classifier: classifier, handler: { _ in .banned }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(), to: fixture.endpoint)

            for _ in 0 ..< 5 {
                let error = await failure {
                    try await fixture.channel.send(fixture.request(), to: fixture.endpoint, waitLimit: .zero)
                }
                #expect(error is RequestPoolError)
            }

            #expect(await fixture.server.log.count == 1)
            #expect(fixture.pool.status.limits["period"]?.resumesAt != nil)
        })
    }

    // MARK: - Saved state

    private func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "RequestPool-\(UUID().uuidString).json")
    }

    @Test func theLastCreditIsSpentOnce() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }
        let credits = PeriodPolicy(allowance: .init(credits: 10_000, per: .month))

        try await withServer(period: credits, storage: .file(file), body: { fixture in
            #expect(await fixture.pool.reconcile(fixture.period, used: 9_999))

            let sent = await withTaskGroup(of: Bool.self) { group in
                for _ in 0 ..< 6 {
                    group.addTask {
                        let reply = try? await fixture.channel.send(
                            fixture.request(),
                            to: fixture.endpoint,
                            waitLimit: .milliseconds(200)
                        )

                        return reply != nil
                    }
                }

                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }

            #expect(sent == 1)
            #expect(await fixture.server.log.count == 1)

            // A relaunch reads the same file.
            let relaunched = RequestPool(storage: .file(file))
            let usage = try #require(await relaunched.usage(of: fixture.period))
            #expect((usage.used, usage.credits) == (10_000, 10_000))
            #expect(usage.renewsAt > Date())
        })
    }

    @Test func pausesOfUnusedProvidersSurviveTwoRelaunches() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }

        try await withServer(storage: .file(file), handler: { _ in .throttled(retryAfter: 7_200) }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)

            // The second launch saves something else.
            let credits = PeriodScope("month", PeriodPolicy(allowance: .init(credits: 10, per: .month)))
            let second = RequestPool(storage: .file(file))
            #expect(await second.reconcile(credits, used: 3))
            let other = RequestEndpoint(id: "other", rateScope: RateScope("other", .fast), periodScopes: [credits])
            _ = try await second.channel("test").perform(on: other, classify: { _ in .lost }, operation: {})

            let third = RequestPool(storage: .file(file))
            let error = await failure {
                try await third.channel("test").send(fixture.request(), to: fixture.endpoint, waitLimit: .zero)
            }

            guard case .notSent(.paused("rate", _)) = error as? RequestPoolError else {
                Issue.record("\(String(describing: error))")
                return
            }

            #expect(await fixture.server.log.count == 1)
            #expect(await third.usage(of: credits)?.used == 4)
        })
    }

    @Test func anActivityWithAPauseLimitDoesNotWaitOutAPause() async throws {
        try await withServer(handler: { _ in .throttled(retryAfter: 30) }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)
            let started = ContinuousClock.now

            let error = await failure {
                try await fixture.channel.run("prices", priority: .standard, pauseLimit: .seconds(5)) {
                    // Another channel keeps the limit.
                    try await fixture.pool.channel("other").send(fixture.request(), to: fixture.endpoint)
                }
            }

            guard case .notSent(.paused("rate", _)) = error as? RequestPoolError else {
                Issue.record("\(String(describing: error))")
                return
            }

            #expect(ContinuousClock.now - started < .seconds(5))
            #expect(await fixture.server.log.count == 1)
        })
    }

    @Test func theLogIsWrittenAsJSONLines() async throws {
        let file = temporaryFile()
        defer { try? FileManager.default.removeItem(at: file) }

        try await withServer { fixture in
            try await burst(3, on: fixture)
            try await fixture.server.writeLog(to: file)
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
            let entries = try lines.map { try JSONDecoder().decode(LogEntry.self, from: Data($0.utf8)) }
            #expect(await entries == fixture.server.log)
        }
    }
}
