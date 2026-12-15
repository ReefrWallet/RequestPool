import Foundation
@testable import RequestPool
import RequestPoolTestServer
import Testing

struct StatusTests {
    private struct Oops: LocalizedError {
        var errorDescription: String? { "oops" }
    }

    private func activity(_ fixture: Fixture, _ name: String = "balances") -> ActivityStatus? {
        fixture.channel.status.activities.first { $0.id.activity == name }
    }

    // MARK: - Activities

    @Test func anActivityCountsItsRequests() async throws {
        let door = Door()

        try await withServer(
            handler: { _ in
                await door.wait()
                return .ok
            },
            body: { fixture in
                let run = Task {
                    try await fixture.channel.run("balances", priority: .standard) {
                        try await withThrowingTaskGroup(of: Void.self) { group in
                            for _ in 0 ..< 8 {
                                group.addTask {
                                    _ = try await fixture.channel.send(fixture.request(), to: fixture.endpoint)
                                }
                            }

                            try await group.waitForAll()
                        }
                    }
                }

                #expect(await eventually { activity(fixture)?.running == 6 && activity(fixture)?.queued == 2 })
                #expect(activity(fixture)?.isRunning == true)
                #expect(fixture.pool.status.running == 6)
                #expect(fixture.pool.status.queued == 2)
                #expect(fixture.pool.channel("other").status == RequestStatus())

                door.open()
                try await run.value
                let done = try #require(activity(fixture))
                #expect((done.queued, done.running, done.finished) == (0, 0, 8))
                #expect(!done.isRunning)
                #expect(done.lastSuccess != nil)
                #expect(done.lastFailure == nil)
                #expect(!fixture.channel.status.isActive)
            }
        )
    }

    @Test func aLaterSuccessClearsTheFailure() async throws {
        try await withServer { fixture in
            await #expect(throws: Oops.self) {
                try await fixture.channel.run("balances", priority: .standard) {
                    throw Oops()
                }
            }
            #expect(activity(fixture)?.lastFailure?.error is Oops)
            #expect(activity(fixture)?.lastSuccess == nil)

            await fixture.channel.run("balances", priority: .standard) {}
            #expect(activity(fixture)?.lastFailure == nil)
            #expect(activity(fixture)?.lastSuccess != nil)
        }
    }

    @Test func cancellationIsNoFailure() async throws {
        try await withServer { fixture in
            for error in [CancellationError(), RequestPoolError.notSent(.cancelled)] as [any Error] {
                _ = await failure {
                    try await fixture.channel.run("balances", priority: .standard) {
                        throw error
                    }
                }
                #expect(activity(fixture)?.lastFailure == nil)
                #expect(activity(fixture)?.lastSuccess == nil)
                #expect(activity(fixture)?.isRunning == false)
            }
        }
    }

    @Test func overlappingRunsAreOneActivity() async throws {
        let door = Door()

        try await withServer { fixture in
            let first = Task { await fixture.channel.run("balances", priority: .standard) { await door.wait() } }
            #expect(await eventually { activity(fixture)?.isRunning == true })
            await fixture.channel.run("balances", priority: .standard) {}
            #expect(activity(fixture)?.isRunning == true)

            door.open()
            await first.value
            #expect(activity(fixture)?.isRunning == false)
            #expect(fixture.channel.status.activities.count == 1)
        }
    }

    @Test func aRequestThatGivesUpIsNoLongerQueued() async throws {
        try await withServer(handler: { _ in .throttled(retryAfter: 60) }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)
            let error = await failure {
                try await fixture.channel.send(fixture.request(), to: fixture.endpoint, waitLimit: .milliseconds(50))
            }

            guard case .notSent(.paused) = error as? RequestPoolError else {
                Issue.record("\(String(describing: error))")
                return
            }

            #expect(!fixture.channel.status.isActive)
        })
    }

    @Test func aRemovedChannelIsForgotten() async throws {
        try await withServer(handler: { _ in .ok.delayed(by: .milliseconds(50)) }, body: { fixture in
            let channel = fixture.pool.channel("gone")
            let run = Task {
                try await channel.run("balances", priority: .standard) {
                    try await channel.send(fixture.request(), to: fixture.endpoint)
                }
            }
            #expect(await eventually { channel.status.running == 1 })
            fixture.pool.removeChannel("gone")
            _ = try await run.value
            #expect(fixture.pool.status == RequestStatus())
        })
    }

    // MARK: - Limits

    /// Nothing is sent after the refusal, so only the scheduler's own timer can report the end of the pause.
    @Test(.timeLimit(.minutes(1))) func pausesAppearAndEndWithoutTraffic() async throws {
        try await withServer(handler: { _ in .throttled(retryAfter: 1) }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)
            let limit = try #require(fixture.channel.status.limits["rate"])
            let seconds = try #require(limit.resumesAt).timeIntervalSinceNow
            #expect((0.5 ... 1.1).contains(seconds))

            var last: RequestStatus?

            for await status in fixture.channel.statusUpdates {
                last = status

                if case .slowed = status.limits["rate"] {
                    break
                }
            }

            #expect(last?.limits["rate"] == .slowed(share: 0.5))
        })
    }

    @Test func channelsShowOnlyScopesTheyUse() async throws {
        try await withServer(handler: { _ in .throttled(retryAfter: 60) }, body: { fixture in
            let other = fixture.pool.channel("other")
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)
            #expect(fixture.channel.status.limits.count == 1)
            #expect(other.status.limits.isEmpty)
            #expect(fixture.pool.status.limits.count == 1)
        })
    }

    @Test func unavailableServersAreShownUntilTheyAnswer() async throws {
        let script = Script([{ _ in .unavailable() }])

        try await withServer(handler: { script.next($0) }, body: { fixture in
            _ = try? await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint)
            #expect(fixture.channel.status.unavailable == ["server"])
            #expect(fixture.channel.status.limits.isEmpty)
            _ = try await fixture.channel.send(fixture.request(), to: fixture.endpoint)
            #expect(fixture.channel.status.unavailable.isEmpty)
        })
    }

    // MARK: - Subscribers

    @Test func aSlowReaderGetsTheLatestStatus() async throws {
        try await withServer { fixture in
            var updates = fixture.channel.statusUpdates.makeAsyncIterator()
            #expect(await updates.next() == RequestStatus())

            for _ in 0 ..< 20 {
                _ = try await fixture.channel.send(fixture.request(), to: fixture.endpoint)
            }

            await fixture.channel.run("balances", priority: .standard) {}
            #expect(await updates.next() == fixture.channel.status)
        }
    }

    @MainActor
    @Test func theModelFollowsItsChannel() async throws {
        let pool = RequestPool()
        let channel = pool.channel("test")
        let model = StatusModel(channel)
        await channel.run("balances", priority: .standard) {}
        #expect(await eventually { model.status == channel.status })
        #expect(model.status.activities.count == 1)
    }

    // MARK: - Context

    @Test func childTasksInheritChannelAndPriority() async throws {
        try await withServer { fixture in
            let prices = Priority.weighted("prices", 3)

            try await fixture.channel.run("prices", priority: prices) {
                let current = try #require(RequestChannel.current)
                #expect(current.name == "test")
                async let child = current.send(fixture.request("/child"), to: fixture.endpoint)
                _ = try await child

                try await current.withPriority(.critical) {
                    _ = try await current.send(fixture.request("/critical"), to: fixture.endpoint)
                }

                // Another channel keeps the priority but isn't part of the activity.
                _ = try await fixture.pool.channel("other").send(fixture.request("/other"), to: fixture.endpoint)
            }

            let log = await fixture.server.log
            #expect(log.map(\.path) == ["/child", "/critical", "/other"])
            #expect(log.map(\.priority) == ["prices", "critical", "prices"])
            #expect(log.map(\.channel) == ["test", "test", "other"])
            #expect(activity(fixture, "prices")?.finished == 2)
            #expect(RequestChannel.current?.name == nil)
        }
    }
}
