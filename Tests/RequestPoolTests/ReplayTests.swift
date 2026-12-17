import Foundation
import RequestPool
import RequestPoolTestServer
import Testing

/// The replay table of ADR-085, one row per policy and reply.
struct ReplayTests {
    enum Refusal: CaseIterable {
        case allowanceSpent
        case dropped
        case etherscan
        case inBandQuota
        case nodeError
        case serverError
        case throttled
        case unavailable

        func reply(to request: TestRequest) -> TestReply {
            switch self {
            case .allowanceSpent: .allowanceSpent
            case .dropped: .dropped
            case .etherscan: .etherscanRefusal()
            case .inBandQuota:
                .rpcError(code: -32_005, message: "rate limited", data: #"{"backoff_seconds":0}"#, to: request)
            case .nodeError: .rpcError(code: -32_000, message: "nonce too low", to: request)
            case .serverError: TestReply(status: 500)
            case .throttled: .throttled(retryAfter: 0)
            case .unavailable: .unavailable(retryAfter: 0)
            }
        }
    }

    struct Row: CustomTestStringConvertible {
        let testDescription: String
        let policy: ReplayPolicy
        let replayed: Set<Refusal>
    }

    static let rows = [
        Row(testDescription: "reads", policy: .reads, replayed: [.etherscan, .inBandQuota, .throttled, .unavailable]),
        Row(testDescription: "submission", policy: .submission, replayed: [.throttled, .unavailable]),
        Row(testDescription: "throttledOnly", policy: .throttledOnly, replayed: [.throttled]),
        Row(testDescription: "never", policy: .never, replayed: [])
    ]

    /// Recognizes the two refusals that aren't standard.
    static let classifier: RequestEndpoint.Classifier = { reply in
        guard case let .http(reply) = reply else {
            return nil
        }

        if reply.status == 402 {
            return .period("period")
        }

        let isRefused = String(bytes: reply.data, encoding: .utf8)?.contains("rate limit reached") == true
        return isRefused ? .rate("rate", end: .after(.zero)) : nil
    }

    @Test(arguments: rows, Refusal.allCases)
    func replaysFollowTheTable(row: Row, refusal: Refusal) async throws {
        let script = Script([{ refusal.reply(to: $0) }])

        try await withServer(classifier: Self.classifier, handler: { script.next($0) }, body: { fixture in
            let log = AttemptLog()
            let error = await failure {
                try await fixture.channel.call("method", on: fixture.node, replay: row.policy, log: log) as Bool
            }

            let isReplayed = row.replayed.contains(refusal)
            #expect((error == nil) == isReplayed, "\(String(describing: error))")
            #expect(await fixture.server.log.count == (isReplayed ? 2 : 1))
            #expect(log.outcomes.count == (isReplayed ? 2 : 1))
        })
    }

    @Test func plainRequestsReplayOnlyWhenTheyAreReads() async throws {
        for (method, count) in [("GET", 2), ("HEAD", 2), ("POST", 1), ("PUT", 1), ("DELETE", 1)] {
            let script = Script([{ _ in .throttled(retryAfter: 0) }])

            try await withServer(handler: { script.next($0) }, body: { fixture in
                _ = try? await fixture.channel.send(fixture.request(method: method), to: fixture.endpoint)
                #expect(await fixture.server.log.count == count, "\(method)")
            })
        }
    }

    /// The case a submission has to tell apart from a plain rejection.
    @Test func theLogShowsAnEarlierAmbiguousAttempt() async throws {
        let script = Script([
            { _ in .unavailable(retryAfter: 0) },
            { .rpcError(code: -32_000, message: "nonce too low", to: $0) }
        ])

        try await withServer(handler: { script.next($0) }, body: { fixture in
            let log = AttemptLog()
            let error = await failure {
                try await fixture.channel.call("send", on: fixture.node, replay: .submission, log: log) as Bool
            }

            #expect((error as? JSONRPCError)?.message == "nonce too low")
            #expect(log.outcomes == [.unavailable(retryAfter: .zero), .failed])
        })
    }

    @Test func aRequestNeverSentLeavesAnEmptyLog() async throws {
        try await withServer { fixture in
            let log = AttemptLog()
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await fixture.channel.call("send", on: fixture.node, log: log) as Bool
            }

            #expect(await failure { try await task.value } as? RequestPoolError == .notSent(.cancelled))
            #expect(log.outcomes.isEmpty)
            #expect(await fixture.server.log.isEmpty)
        }
    }

    @Test func cancellingInFlightIsInterrupted() async throws {
        try await withServer(handler: { _ in .ok.delayed(by: .seconds(30)) }, body: { fixture in
            let log = AttemptLog()
            let task = Task { try await fixture.channel.call("send", on: fixture.node, log: log) as Bool }
            #expect(await eventually { await fixture.server.peakConcurrency == 1 })
            task.cancel()

            #expect(await failure { try await task.value } as? RequestPoolError == .interrupted(.cancelled))
            #expect(log.outcomes == [.lost])
        })
    }
}
