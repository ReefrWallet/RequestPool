import Foundation
import RequestPoolTestServer
import Testing
@testable import RequestPool

struct HTTPTransportTests {
    private static let credits = PeriodPolicy(allowance: .init(credits: 10, per: .month))

    private func reply(_ headers: [String: String], status: Int = 429) throws -> HTTPReply {
        let url = try #require(URL(string: "http://localhost"))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)
        return try HTTPReply(data: Data(), response: #require(response))
    }

    // MARK: - Retry-After

    @Test(arguments: [
        ("5", QuotaSignal.End.after(.seconds(5))),
        ("0", .after(.zero)),
        ("7200", .after(.seconds(7_200))),
        ("Tue, 15 Dec 2026 12:01:30 GMT", .after(.seconds(90))),
        // Already over by the server's clock.
        ("Tue, 15 Dec 2026 11:00:00 GMT", .after(.zero)),
        ("-1", .unknown),
        ("1e300", .unknown),
        ("inf", .unknown),
        ("nan", .unknown),
        ("soon", .unknown)
    ])
    func retryAfterIsRead(value: String, expected: QuotaSignal.End) throws {
        let reply = try reply(["Retry-After": value, "Date": "Tue, 15 Dec 2026 12:00:00 GMT"])
        #expect(reply.retryAfter == expected)
    }

    @Test func aMissingRetryAfterIsUnknown() throws {
        #expect(try reply([:]).retryAfter == .unknown)
    }

    // MARK: - Outcomes

    @Test func otherStatusesKeepTheirBody() async throws {
        try await withServer(handler: { _ in TestReply(status: 400, body: "already known") }, body: { fixture in
            let error = await failure { try await fixture.channel.send(fixture.request(), to: fixture.endpoint) }

            guard case let TransportError.status(reply) = try #require(error) else {
                Issue.record("\(String(describing: error))")
                return
            }

            #expect(reply.status == 400)
            #expect(reply.data == Data("already known".utf8))
        })
    }

    /// A server that isn't there costs no credit; one that hangs up might have counted the request.
    @Test func onlyRequestsThatLeftTheDeviceUseCredits() async throws {
        try await withServer(period: Self.credits, handler: { _ in .dropped }, body: { fixture in
            let log = AttemptLog()
            let dropped = await failure {
                try await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint, log: log)
            }

            guard case TransportError.connection(_, wasSent: true) = try #require(dropped) else {
                Issue.record("\(String(describing: dropped))")
                return
            }

            #expect(log.outcomes == [.lost])
            #expect(await fixture.pool.usage(of: fixture.period)?.used == 1)

            await fixture.server.stop()
            let refusedLog = AttemptLog()
            let refused = await failure {
                try await fixture.channel.send(fixture.request(method: "POST"), to: fixture.endpoint, log: refusedLog)
            }

            guard case TransportError.connection(_, wasSent: false) = try #require(refused) else {
                Issue.record("\(String(describing: refused))")
                return
            }

            #expect(refusedLog.outcomes == [.unreachable])
            #expect(await fixture.pool.usage(of: fixture.period)?.used == 1)
        })
    }

    /// 503 delays the request that got it and nothing else.
    @Test func unavailabilityDelaysOnlyItsOwnRequest() async throws {
        let script = Script([{ _ in .unavailable(retryAfter: 3) }])

        try await withServer(handler: { script.next($0) }, body: { fixture in
            let clock = ContinuousClock()
            let start = clock.now
            async let delayed = fixture.channel.send(fixture.request("/delayed"), to: fixture.endpoint)
            #expect(await eventually { await fixture.server.log.count == 1 })

            _ = try await fixture.channel.send(fixture.request("/other"), to: fixture.endpoint)
            #expect(start.duration(to: clock.now) < .seconds(2.9))
            #expect(fixture.pool.status.limits.isEmpty)

            _ = try await delayed
            #expect(start.duration(to: clock.now) >= .seconds(3))
            #expect(await fixture.server.log.map(\.path) == ["/delayed", "/other", "/delayed"])
        })
    }

    @Test func descriptionsNeverContainTheURL() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:1/v3/secret-key"))
        let pool = RequestPool()
        let error = await failure {
            try await pool.channel("test").send(URLRequest(url: url), to: RequestEndpoint(url: url))
        }
        #expect(try #require(error).localizedDescription.contains("secret-key") == false)
    }

    // MARK: - Endpoints

    @Test func endpointsOfAURLShareAnOriginButNotAKey() throws {
        let first = try RequestEndpoint(url: #require(URL(string: "https://Node.example:8443/v3/key-one")))
        let second = try RequestEndpoint(url: #require(URL(string: "https://node.example:8443/v3/key-two")))

        #expect(first.id == "https://node.example:8443")
        #expect(first.id == second.id)
        #expect(first.rateScope == second.rateScope)
        #expect(first.periodScopes != second.periodScopes)
        #expect(!first.periodScopes[0].id.value.contains("key-one"))
    }

    @Test func requestsAreTaggedOnlyOnRequest() async throws {
        try await withServer { fixture in
            let request = fixture.request()
            let channel = RequestPool().channel("private")
            _ = try await channel.send(request, to: fixture.endpoint)
            _ = try await fixture.channel.send(request, to: fixture.endpoint)
            #expect(await fixture.server.log.map(\.channel) == [nil, "test"])
            #expect(await fixture.server.log.map(\.priority) == [nil, "standard"])
        }
    }
}
