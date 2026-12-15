import Foundation
@testable import RequestPool
import Testing

/// Streams, run by operations of the test's own since the server has none.
struct ChannelStreamTests {
    private struct Exhausted: Error {}

    private let endpoint = RequestEndpoint(id: "node", rateScope: RateScope("rate", .fast))
    private let pool = RequestPool()

    private var channel: RequestChannel {
        pool.channel("test")
    }

    private static let classify: @Sendable (any Error) -> AttemptOutcome = { error in
        error is Exhausted ? .quota(.rate("rate", end: .after(.milliseconds(50)))) : .lost
    }

    @Test func aRefusalAfterTheFirstMessagePausesAndReachesTheCaller() async throws {
        let opens = Counter()
        let error = await failure {
            try await channel.openStream(on: endpoint, replay: .reads, classify: Self.classify) { opened in
                opens.increment()
                await opened()
                throw Exhausted()
            }
        }

        #expect(error is Exhausted)
        #expect(opens.value == 1)
        let budget = try #require(await pool.scheduler.state.budget("rate"))
        #expect(budget.rate == 500)
        #expect(channel.status.limits["rate"] != nil)
    }

    @Test func aRefusalBeforeTheFirstMessageIsReplayed() async throws {
        let opens = Counter()
        let messages = try await channel.openStream(on: endpoint, replay: .reads, classify: Self.classify) { opened in
            if opens.increment() == 1 {
                throw Exhausted()
            }

            await opened()
            return 3
        }

        #expect(messages == 3)
        #expect(opens.value == 2)
    }

    @Test func streamsUseNoSlotsAndHaveTheirOwnLimits() async throws {
        let door = Door()
        let policy = EndpointPolicy(slots: 1, criticalSlots: 0, openingStreams: 2, openStreams: 3)
        let endpoint = RequestEndpoint(id: "small", policy: policy, rateScope: RateScope("rate", .fast))
        let opens = Counter()
        let streams = (0 ..< 3).map { _ in
            Task {
                try await channel.openStream(on: endpoint, classify: Self.classify) { opened in
                    opens.increment()
                    await opened()
                    await door.wait()
                }
            }
        }

        #expect(await eventually { opens.value == 3 })
        #expect(await pool.scheduler.state.slotsInUse("small") == (0, 0))
        #expect(!channel.status.isActive)
        #expect(try await channel.perform(on: endpoint, classify: Self.classify) { 5 } == 5)

        let error = await failure {
            try await channel.openStream(on: endpoint, classify: Self.classify) { _ in }
        }
        #expect(error as? RequestPoolError == .notSent(.streamLimit))

        door.open()

        for stream in streams {
            try await stream.value
        }

        try await channel.openStream(on: endpoint, classify: Self.classify) { _ in }
    }

    @Test func otherTransportsReplayInBandRefusals() async throws {
        for (replay, expected) in [(ReplayPolicy.reads, 2), (.submission, 1), (.never, 1)] {
            let calls = Counter()
            let log = AttemptLog()
            _ = try? await channel.perform(on: endpoint, replay: replay, log: log, classify: Self.classify) {
                if calls.increment() == 1 {
                    throw Exhausted()
                }
            }
            #expect(calls.value == expected)
            #expect(log.outcomes.count == expected)
        }
    }
}
