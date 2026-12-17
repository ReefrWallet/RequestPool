import Foundation
import RequestPoolTestServer
import Testing
@testable import RequestPool

struct JSONRPCTests {
    private static let infuraDaily = JSONRPCError(
        code: -32_005,
        message: "daily request count exceeded, request rate limited",
        data: Data(#"{"rate":{"allowed_rps":1,"backoff_seconds":30,"current_rps":1.4},"see":"dashboard"}"#.utf8)
    )

    private static let endpoint = RequestEndpoint(
        id: "node",
        rateScope: RateScope("rate", .fast),
        periodScopes: [PeriodScope("period")]
    )

    // MARK: - Classification

    @Test(arguments: [
        (infuraDaily, QuotaSignal.period("period", end: .after(.seconds(30)))),
        (.init(code: 429, message: "exceeded its compute units per second capacity"), .rate("rate")),
        (.init(code: 429, message: "Monthly capacity limit exceeded."), .period("period")),
        (.init(code: -32_007, message: "100/second request limit reached"), .rate("rate")),
        (
            .init(code: -32_005, message: "slow down", data: Data(#"{"retry_after":2}"#.utf8)),
            .rate("rate", end: .after(.seconds(2)))
        ),
        (
            .init(code: -32_005, message: "slow down", data: Data(#"{"rate":{"allowed_rps":0.5}}"#.utf8)),
            .rate("rate", allowedRate: 0.5)
        ),
        (.init(code: 429, message: "slow down", data: Data(#"{"allowed_rps":0}"#.utf8)), .rate("rate")),
        (.init(code: -32_005, message: "limit exceeded"), nil),
        (.init(code: -32_005, message: "query returned more than 10000 results"), nil),
        (.init(code: -32_602, message: "block range too large, rate limit applies"), nil),
        (.init(code: -32_000, message: "nonce too low"), nil)
    ] as [(JSONRPCError, QuotaSignal?)])
    func quotaErrorsAreRecognized(error: JSONRPCError, expected: QuotaSignal?) {
        #expect(Self.endpoint.signal(for: .rpcError(error)) == expected)
    }

    // MARK: - Single calls

    @Test func aCallReturnsItsResult() async throws {
        try await withServer(handler: { .rpcResult(#""0x10""#, to: $0) }, body: { fixture in
            let block: String = try await fixture.channel.call("eth_blockNumber", on: fixture.node)
            #expect(block == "0x10")
        })
    }

    @Test func nullIsAResultOnlyWhereAllowed() async throws {
        try await withServer(handler: { .rpcResult("null", to: $0) }, body: { fixture in
            let receipt: String? = try await fixture.channel.call("receipt", on: fixture.node)
            #expect(receipt == nil)

            let error = await failure { try await fixture.channel.call("block", on: fixture.node) as String }
            guard case TransportError.invalidReply = try #require(error) else {
                Issue.record("\(String(describing: error))")
                return
            }
        })
    }

    @Test func nodeErrorsPassUnchanged() async throws {
        let data = #"{"reason":["a",1.5,null,true]}"#

        try await withServer(
            handler: { .rpcError(code: 3, message: "execution reverted", data: data, to: $0) },
            body: { fixture in
                for isRaw in [false, true] {
                    let thrown = await failure {
                        if isRaw {
                            _ = try await fixture.channel.callRaw("eth_call", params: Data("[]".utf8), on: fixture.node)
                        } else {
                            _ = try await fixture.channel.call("eth_call", on: fixture.node) as String
                        }
                    }

                    let error = try #require(thrown as? JSONRPCError)
                    #expect(error.code == 3)
                    #expect(error.message == "execution reverted")
                    #expect(error.quota == nil)
                    let object = try JSONSerialization.jsonObject(with: #require(error.data)) as? NSDictionary
                    #expect(object == ["reason": ["a", 1.5, NSNull(), true]])
                }
            }
        )
    }

    @Test(arguments: ["null", "5", "true", #""0x1""#, #"{"a":[1]}"#])
    func rawCallsReturnAnyResult(result: String) async throws {
        try await withServer(handler: { .rpcResult(result, to: $0) }, body: { fixture in
            let data = try await fixture.channel.callRaw(
                "any",
                params: Data(#"["0x1",{"a":1}]"#.utf8),
                on: fixture.node
            )
            #expect(String(bytes: data, encoding: .utf8) == result)
        })
    }

    @Test func anErrorMemberSetToNullIsNoError() async throws {
        try await withServer(handler: { .rpc($0) { _ in #""result":7,"error":null"# } }, body: { fixture in
            #expect(try await fixture.channel.call("any", on: fixture.node) == 7)
            let raw = try await fixture.channel.callRaw("any", params: Data("[]".utf8), on: fixture.node)
            #expect(raw == Data("7".utf8))
        })
    }

    // MARK: - Spent allowances

    /// The refusal is in the body of an HTTP error, and lowering the rate wouldn't help.
    @Test(arguments: [402, 429, 200])
    func aSpentDailyAllowancePausesWithoutSlowing(status: Int) async throws {
        try await withServer(
            handler: { request in
                var reply = TestReply.rpcError(code: -32_005, message: "daily request count exceeded", to: request)
                reply.status = status
                return reply
            },
            body: { fixture in
                _ = await failure { try await fixture.channel.call("any", on: fixture.node, replay: .reads) as Bool }
                #expect(await fixture.server.log.count == 1)
                #expect(await fixture.pool.scheduler.state.budget("rate")?.isThrottled == false)

                let next = await failure {
                    try await fixture.channel.call("any", on: fixture.node, waitLimit: .zero) as Bool
                }

                guard case let .notSent(.paused(scope, resumesAt)) = next as? RequestPoolError else {
                    Issue.record("\(String(describing: next))")
                    return
                }

                #expect(scope == "period")
                let pause = try #require(resumesAt).timeIntervalSinceNow
                #expect(abs(pause - 3_600) < 5)
                #expect(await fixture.server.log.count == 1)
            }
        )
    }

    // MARK: - Batches

    @Test func batchResultsKeepTheirOrderAndErrors() async throws {
        try await withServer(
            handler: { request in
                var reply = TestReply.rpc(request) { index in
                    index == 1 ? TestReply.rpcErrorMember(code: -32_000, message: "reverted") : "\"result\":\(index)"
                }

                // Nodes may answer in any order, and leave calls out.
                var items = (try? JSONSerialization.jsonObject(with: reply.body)) as? [Any] ?? []
                items.remove(at: 2)
                items.reverse()
                reply.body = (try? JSONSerialization.data(withJSONObject: items)) ?? Data()
                return reply
            },
            body: { fixture in
                let results: [Result<Int, any Error>] = try await fixture.channel.callBatch(
                    "any",
                    [["a"], ["b"], ["c"], ["d"]],
                    on: fixture.node
                )

                #expect(results.map { try? $0.get() } == [0, nil, nil, 3])
                #expect(await failure { try results[1].get() } as? JSONRPCError
                    == JSONRPCError(code: -32_000, message: "reverted"))
                #expect(await failure { try results[2].get() } is TransportError)
                #expect(await fixture.server.log.count == 1)
            }
        )
    }

    @Test func aRefusedItemSlowsTheScopeButTheBatchIsNotRepeated() async throws {
        try await withServer(
            handler: { request in
                .rpc(request) { index in
                    index == 0 ? #""result":1"# : TestReply.rpcErrorMember(code: 429, message: "rate limit")
                }
            },
            body: { fixture in
                let results: [Result<Int, any Error>] = try await fixture.channel.callBatch(
                    "any",
                    [[1], [2]],
                    on: fixture.node,
                    replay: .reads
                )

                #expect(try results[0].get() == 1)
                let refusal = await failure { try results[1].get() }
                #expect((refusal as? JSONRPCError)?.quota == .rate("rate"))
                #expect(await fixture.server.log.count == 1)
                #expect(await fixture.pool.scheduler.state.budget("rate")?.rate == 500)
            }
        )
    }

    @Test func largeBatchesAreSplitAndCharged() async throws {
        try await withServer(
            rate: .known(perSecond: 1, burst: 60, largestCost: 20, oversize: .split),
            handler: { request in .rpc(request) { _ in "\"result\":\(request.rpcCallCount)" } },
            body: { fixture in
                let results: [Result<Int, any Error>] = try await fixture.channel.callBatch(
                    "any",
                    Array(repeating: [0], count: 45),
                    on: fixture.node
                )

                #expect(try results.map { try $0.get() }
                    == Array(repeating: 20, count: 40) + Array(repeating: 5, count: 5))
                #expect(await fixture.server.log.count == 3)
                let tokens = try #require(await fixture.pool.scheduler.state.budget("rate")).tokens
                #expect((15 ..< 17).contains(tokens))
            }
        )
    }

    @Test func largeBatchesAreRejectedIfThePolicySaysSo() async throws {
        try await withServer(rate: .known(perSecond: 10, burst: 10, largestCost: 3), body: { fixture in
            let error = await failure {
                try await fixture.channel.callBatch("any", [1, 2, 3, 4].map { [$0] }, on: fixture.node)
                    as [Result<Int, any Error>]
            }
            #expect(error as? RequestPoolError == .notSent(.tooLarge(largestCost: 3)))
            #expect(await fixture.server.log.isEmpty)
        })
    }

    @Test func partsOfASplitBatchFailSeparately() async throws {
        try await withServer(
            handler: { request in
                request.rpcCallCount == 20 ? .rpcResult("1", to: request) : TestReply(status: 500)
            },
            body: { fixture in
                let results: [Result<Int, any Error>] = try await fixture.channel.callBatch(
                    "any",
                    Array(repeating: [0], count: 25),
                    on: fixture.node
                )
                #expect(results.map { (try? $0.get()) != nil }
                    == Array(repeating: true, count: 20) + Array(repeating: false, count: 5))
            }
        )
    }

    @Test func aNodeWithoutBatchesFailsTheWholeCall() async throws {
        let body = #"{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"batch not supported"}}"#

        try await withServer(handler: { _ in TestReply(body: body) }, body: { fixture in
            let error = await failure {
                try await fixture.channel.callBatch("any", [[1], [2]], on: fixture.node) as [Result<Int, any Error>]
            }
            #expect((error as? JSONRPCError)?.message == "batch not supported")
        })
    }
}
