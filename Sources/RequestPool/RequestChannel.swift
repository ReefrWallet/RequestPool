import Foundation

/// Who a request belongs to, inherited by child tasks.
struct RequestContext: Sendable {
    @TaskLocal static var current: RequestContext?

    var activity: String?
    var channel: String
    var pauseLimit: Duration?
    var pool: RequestPool
    var priority: Priority
}

/// Sends the requests of one account or purpose and reports on them.
public struct RequestChannel: Sendable {
    /// Names used in the headers of tagged requests. See ``RequestPool/init(session:storage:tagsRequests:)``.
    public enum TagHeader {
        /// Carries the channel's name.
        public static let channel = "X-RequestPool-Channel"
        /// Carries the priority's name.
        public static let priority = "X-RequestPool-Priority"
    }

    /// Identifies the channel within its pool.
    public let name: String
    let pool: RequestPool

    /// The channel of the enclosing ``run(_:priority:operation:)``, for code that isn't told its channel.
    public static var current: RequestChannel? {
        RequestContext.current.map { RequestChannel(name: $0.channel, pool: $0.pool) }
    }

    // MARK: - Status

    /// What this channel is doing.
    public var status: RequestStatus {
        pool.board.status(name)
    }

    /// The current status, then every change. A slow reader gets only the latest.
    public var statusUpdates: AsyncStream<RequestStatus> {
        pool.board.updates(name)
    }

    // MARK: - Activities

    /// Runs an activity. Its requests, and those of its child tasks, get this channel and priority.
    ///
    /// What `operation` throws becomes the activity's last failure, unless it was cancelled.
    ///
    /// - Parameter pauseLimit: Longest pause its requests wait out. When a scope is paused for longer, they fail
    ///   at once. `nil` lets them wait as long as their own limits allow.
    nonisolated(nonsending) public func run<Value>(
        _ activity: String,
        priority: Priority,
        pauseLimit: Duration? = nil,
        operation: nonisolated(nonsending) () async throws -> Value
    ) async rethrows -> Value {
        pool.board.start(activity, channel: name)
        let context = RequestContext(
            activity: activity,
            channel: name,
            pauseLimit: pauseLimit,
            pool: pool,
            priority: priority
        )

        do {
            let value = try await RequestContext.$current.withValue(context, operation: operation)
            pool.board.end(activity, channel: name, error: nil, date: Date())
            return value
        } catch {
            pool.board.end(activity, channel: name, error: error, date: Date())
            throw error
        }
    }

    /// Runs `operation` with another priority, in the same activity.
    ///
    /// Keep ``Priority/critical`` around single submissions: tasks started inside inherit it.
    nonisolated(nonsending) public func withPriority<Value>(
        _ priority: Priority,
        operation: nonisolated(nonsending) () async throws -> Value
    ) async rethrows -> Value {
        var context = context
        context.priority = priority
        return try await RequestContext.$current.withValue(context, operation: operation)
    }

    // MARK: - HTTP

    /// Sends an HTTP request and returns a 2xx reply.
    ///
    /// - Parameters:
    ///   - endpoint: The quotas the request counts against.
    ///   - cost: What each attempt is charged, in the rate scope's units.
    ///   - replay: When to send again. `nil` means ``ReplayPolicy/reads`` for GET and HEAD, otherwise never.
    ///   - waitLimit: Longest total time to wait in queues and pauses.
    ///   - session: Replaces the pool's session.
    ///   - log: Records how each attempt ended.
    /// - Throws: ``TransportError`` for what the server or connection did, ``RequestPoolError`` if waiting ended it.
    public func send(
        _ request: URLRequest,
        to endpoint: RequestEndpoint,
        cost: Double = 1,
        replay: ReplayPolicy? = nil,
        waitLimit: Duration = .seconds(60),
        session: URLSession? = nil,
        log: AttemptLog? = nil
    ) async throws -> HTTPReply {
        let isRead = ["GET", "HEAD"].contains(request.httpMethod ?? "GET")
        let transport = HTTPTransport(session: session ?? pool.session)
        let request = tagged(request)

        return try await schedule(
            endpoint,
            cost: cost,
            replay: replay ?? (isRead ? .reads : .never),
            waitLimit: waitLimit,
            log: log
        ) {
            await transport.attempt(request, endpoint: endpoint)
        }
    }

    // MARK: - Other transports

    /// Schedules a request made by other means, such as gRPC or a socket.
    ///
    /// `classify` says what an error means: ``AttemptOutcome/lost`` unless the server's answer is known. Its
    /// quota refusals count as in-band for `replay`.
    public func perform<Value: Sendable>(
        on endpoint: RequestEndpoint,
        cost: Double = 1,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        log: AttemptLog? = nil,
        classify: @escaping @Sendable (any Error) -> AttemptOutcome,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await schedule(endpoint, cost: cost, replay: replay, waitLimit: waitLimit, log: log) {
            do {
                return Attempt(.success, .success(try await operation()))
            } catch {
                return Attempt(classify(error), .failure(error), isInBand: true)
            }
        }
    }

    /// Runs a stream for as long as `operation` does. It uses the endpoint's stream limits instead of a slot.
    ///
    /// `operation` must await the closure it gets at its first message. After that the stream is never opened
    /// again here; an error pauses its scope if `classify` says so, and is thrown.
    public func openStream<Value: Sendable>(
        on endpoint: RequestEndpoint,
        cost: Double = 1,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        classify: @escaping @Sendable (any Error) -> AttemptOutcome,
        operation: @escaping @Sendable (_ opened: @escaping @Sendable () async -> Void) async throws -> Value
    ) async throws -> Value {
        await pool.scheduler.register(endpoint)
        let (board, context) = (pool.board, context)

        return try await pool.scheduler.performStream(
            request(endpoint, cost: cost, kind: .stream, context: context),
            replay: replay,
            waitLimit: waitLimit,
            onPhase: { board.noteStream($0, context: context, endpoint: endpoint) },
            operation: { opened in
                do {
                    return Attempt(.success, .success(try await operation(opened)))
                } catch {
                    return Attempt(classify(error), .failure(error), isInBand: true)
                }
            }
        )
    }

    // MARK: - Internal

    func schedule<Value: Sendable>(
        _ endpoint: RequestEndpoint,
        cost: Double,
        replay: ReplayPolicy,
        waitLimit: Duration,
        log: AttemptLog?,
        attempt: @Sendable () async -> Attempt<Value>
    ) async throws -> Value {
        await pool.scheduler.register(endpoint)
        let (board, context) = (pool.board, context)

        return try await pool.scheduler.perform(
            request(endpoint, cost: cost, kind: .unary, context: context),
            replay: replay,
            waitLimit: waitLimit,
            onPhase: { phase in
                if case let .settled(outcome) = phase {
                    log?.append(outcome)
                }

                board.note(phase, context: context, endpoint: endpoint)
            },
            operation: attempt
        )
    }

    func tagged(_ request: URLRequest) -> URLRequest {
        guard pool.tagsRequests else {
            return request
        }

        var request = request
        request.setValue(name, forHTTPHeaderField: TagHeader.channel)
        request.setValue(context.priority.name, forHTTPHeaderField: TagHeader.priority)
        return request
    }

    /// The enclosing context if it belongs to this channel, or just its priority and pause limit otherwise.
    private var context: RequestContext {
        let current = RequestContext.current

        if let current, current.channel == name, current.pool === pool {
            return current
        }

        return RequestContext(
            channel: name,
            pauseLimit: current?.pauseLimit,
            pool: pool,
            priority: current?.priority ?? .standard
        )
    }

    private func request(
        _ endpoint: RequestEndpoint,
        cost: Double,
        kind: ScheduledRequest.Kind,
        context: RequestContext
    ) -> ScheduledRequest {
        ScheduledRequest(
            endpoint: endpoint.id,
            rateScope: endpoint.rateScope.id,
            periodScopes: endpoint.periodScopes.map(\.id),
            priority: context.priority,
            channel: name,
            cost: cost,
            kind: kind,
            pauseLimit: context.pauseLimit
        )
    }
}
