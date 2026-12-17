import Foundation
import Network
import RequestPool

/// An HTTP server on this machine that enforces limits like a provider's and logs every request.
///
/// Create the client's ``RequestPool`` with `tagsRequests: true` to have channels and priorities in the log.
public actor TestServer {
    /// Answers a request that passed the limits.
    public typealias Handler = @Sendable (TestRequest) async -> TestReply

    /// A quota the server enforces.
    public struct Limit: Sendable {
        /// Refusals after which the caller is banned for good; `nil` never bans.
        public var bansAfter: Int?
        /// What a banned caller gets.
        public var ban: TestReply
        /// Most cost accepted at one moment.
        public var burst: Double
        /// What a request costs.
        public var cost: @Sendable (TestRequest) -> Double
        /// Cost accepted per second.
        public var perSecond: Double
        /// What a request over the limit gets.
        public var refusal: TestReply

        /// Creates a limit. A request costs 1 unless `cost` says otherwise.
        public init(
            perSecond: Double,
            burst: Double,
            refusal: TestReply = .throttled(),
            bansAfter: Int? = nil,
            ban: TestReply = .banned,
            cost: @escaping @Sendable (TestRequest) -> Double = { _ in 1 }
        ) {
            self.ban = ban
            self.bansAfter = bansAfter
            self.burst = burst
            self.cost = cost
            self.perSecond = perSecond
            self.refusal = refusal
        }
    }

    private struct Bucket {
        let limit: Limit
        var refusals = 0
        var tokens: Double
        var updatedAt: ContinuousClock.Instant

        /// The refusal, or `nil` if the request is accepted.
        mutating func check(_ request: TestRequest, at now: ContinuousClock.Instant) -> TestReply? {
            let elapsed = updatedAt.duration(to: now) / .seconds(1)
            tokens = min(limit.burst, tokens + limit.perSecond * elapsed)
            updatedAt = now

            if let bansAfter = limit.bansAfter, refusals >= bansAfter {
                return limit.ban
            }

            let cost = limit.cost(request)

            guard tokens >= cost else {
                refusals += 1
                return limit.refusal
            }

            tokens -= cost
            return nil
        }
    }

    /// Every request answered or dropped so far, in the order they finished.
    public private(set) var log: [LogEntry] = []
    /// Most requests handled at once.
    public private(set) var peakConcurrency = 0

    private var buckets: [Bucket]
    private let clock = ContinuousClock()
    private var concurrency = 0
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let handler: Handler
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "TestServer")
    private let startedAt: ContinuousClock.Instant

    /// Creates a server. Call ``start()`` to run it.
    public init(limits: [Limit] = [], handler: @escaping Handler = { _ in .ok }) {
        let now = ContinuousClock().now
        buckets = limits.map { Bucket(limit: $0, tokens: $0.burst, updatedAt: now) }
        self.handler = handler
        startedAt = now
    }

    /// Listens on a free loopback port and returns the server's URL.
    public func start() async throws -> URL {
        precondition(listener == nil, "A server starts once")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.serve(connection) }
        }

        let states = AsyncThrowingStream<Void, any Error> { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: continuation.finish()
                case let .failed(error), let .waiting(error): continuation.finish(throwing: error)
                default: break
                }
            }
        }

        listener.start(queue: queue)
        for try await _ in states {}

        guard let port = listener.port, let url = URL(string: "http://127.0.0.1:\(port.rawValue)") else {
            throw URLError(.cannotConnectToHost)
        }

        return url
    }

    /// Closes the port and every connection.
    public func stop() {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
        connections = [:]
    }

    /// Writes the log as one JSON object per line.
    public func writeLog(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let lines = try log.map { try encoder.encode($0) + Data("\n".utf8) }
        try Data(lines.joined()).write(to: url)
    }

    // MARK: - Connections

    private func serve(_ connection: NWConnection) async {
        connections[ObjectIdentifier(connection)] = connection
        connection.start(queue: queue)
        var buffer = Data()

        while let request = await connection.receiveRequest(buffer: &buffer) {
            guard await answer(request, on: connection) else {
                break
            }
        }

        connection.cancel()
        connections[ObjectIdentifier(connection)] = nil
    }

    /// Returns `false` if the connection is to be closed.
    private func answer(_ request: TestRequest, on connection: NWConnection) async -> Bool {
        let arrival = clock.now
        concurrency += 1
        peakConcurrency = max(peakConcurrency, concurrency)
        let concurrencyAtArrival = concurrency
        var refusal: TestReply?

        for index in buckets.indices where refusal == nil {
            refusal = buckets[index].check(request, at: arrival)
        }

        let reply: TestReply = if let refusal {
            refusal
        } else {
            await handler(request)
        }

        if reply.delay > .zero {
            try? await Task.sleep(for: reply.delay)
        }

        concurrency -= 1
        log.append(LogEntry(
            arrival: startedAt.duration(to: arrival) / .seconds(1),
            channel: request.headers[RequestChannel.TagHeader.channel.lowercased()],
            concurrency: concurrencyAtArrival,
            finish: startedAt.duration(to: clock.now) / .seconds(1),
            isRefused: refusal != nil,
            method: request.method,
            path: request.path,
            priority: request.headers[RequestChannel.TagHeader.priority.lowercased()],
            status: reply.status
        ))

        guard reply.status != nil else {
            return false
        }

        return await connection.send(reply.encoded)
    }
}
