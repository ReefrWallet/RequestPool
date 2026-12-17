import Foundation
import RequestPool
import RequestPoolTestServer
import Synchronization

/// Policies fast enough for tests against a real server.
extension RatePolicy {
    static let fast = RatePolicy.known(perSecond: 1_000, burst: 100, largestCost: 20, oversize: .split)
}

/// A running server with a pool and endpoint to reach it.
struct Fixture {
    let endpoint: RequestEndpoint
    let pool: RequestPool
    let server: TestServer
    let url: URL

    var channel: RequestChannel {
        pool.channel("test")
    }

    var node: JSONRPCNode {
        JSONRPCNode(url: url, endpoint: endpoint)
    }

    /// The endpoint's only period scope.
    var period: PeriodScope {
        endpoint.periodScopes[0]
    }

    func request(_ path: String = "/", method: String = "GET") -> URLRequest {
        var request = URLRequest(url: url.appending(path: path))
        request.httpMethod = method
        return request
    }
}

/// Runs `body` against a server that answers with `handler`, then stops it.
func withServer<Value>(
    rate: RatePolicy = .fast,
    period: PeriodPolicy = PeriodPolicy(),
    limits: [TestServer.Limit] = [],
    storage: RequestPool.Storage = .none,
    classifier: RequestEndpoint.Classifier? = nil,
    handler: @escaping TestServer.Handler = { _ in .ok },
    body: (Fixture) async throws -> Value
) async throws -> Value {
    let server = TestServer(limits: limits, handler: handler)
    let url = try await server.start()
    let endpoint = RequestEndpoint(
        id: "server",
        rateScope: RateScope("rate", rate),
        periodScopes: [PeriodScope("period", period)],
        classifier: classifier
    )

    let pool = RequestPool(storage: storage, tagsRequests: true)
    let fixture = Fixture(endpoint: endpoint, pool: pool, server: server, url: url)
    let result: Result<Value, any Error>

    do {
        result = try await .success(body(fixture))
    } catch {
        result = .failure(error)
    }

    await server.stop()
    return try result.get()
}

/// Answers the first requests from a script, later ones with success.
final class Script: Sendable {
    private let replies: Mutex<[@Sendable (TestRequest) -> TestReply]>

    init(_ replies: [@Sendable (TestRequest) -> TestReply]) {
        self.replies = Mutex(replies.reversed())
    }

    func next(_ request: TestRequest) -> TestReply {
        let reply = replies.withLock { $0.popLast() }
        return reply?(request) ?? .rpcResult("true", to: request)
    }
}

final class Counter: Sendable {
    private let count = Mutex(0)

    var value: Int {
        count.withLock { $0 }
    }

    @discardableResult
    func increment() -> Int {
        count.withLock {
            $0 += 1
            return $0
        }
    }
}

/// A door that stays shut until opened.
final class Door: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    }

    func open() {
        continuation.finish()
    }

    func wait() async {
        for await _ in stream {}
    }
}

/// The failure of an operation expected to throw.
func failure(_ operation: () async throws -> some Any) async -> (any Error)? {
    do {
        _ = try await operation()
        return nil
    } catch {
        return error
    }
}
