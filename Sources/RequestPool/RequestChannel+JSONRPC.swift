import Foundation

/// JSON-RPC calls.
public extension RequestChannel {
    /// Calls a JSON-RPC method.
    ///
    /// - Parameters:
    ///   - replay: When to send again. Pass ``ReplayPolicy/reads`` for anything that changes nothing.
    /// - Throws: ``JSONRPCError`` for the node's own errors, otherwise as
    ///   ``send(_:to:cost:replay:waitLimit:session:log:)``.
    func call<Value: Decodable & Sendable>(
        _ method: String,
        _ params: some Encodable = [String](),
        on node: JSONRPCNode,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        session: URLSession? = nil,
        log: AttemptLog? = nil
    ) async throws -> Value {
        let body = try JSONEncoder().encode(RPCRequest(id: 1, method: method, params: params))

        return try await post(body, to: node, replay: replay, waitLimit: waitLimit, session: session, log: log) {
            RPCCodec.settle(RPCCodec.result($0.data), endpoint: node.endpoint)
        }
    }

    /// Calls a JSON-RPC method with parameters that are already JSON, and returns its result as JSON.
    ///
    /// For calls passed on from elsewhere: any result is allowed, including `null`.
    func callRaw(
        _ method: String,
        params: Data,
        on node: JSONRPCNode,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        session: URLSession? = nil,
        log: AttemptLog? = nil
    ) async throws -> Data {
        var body = Data(#"{"jsonrpc":"2.0","id":1,"method":"#.utf8)
        body.append(try JSONEncoder().encode(method))
        body.append(Data(#","params":"#.utf8))
        body.append(params)
        body.append(Data("}".utf8))

        return try await post(body, to: node, replay: replay, waitLimit: waitLimit, session: session, log: log) {
            RPCCodec.settle(RPCCodec.rawResult($0.data), endpoint: node.endpoint)
        }
    }

    /// Calls one method with several sets of parameters.
    ///
    /// Results are in the order of `params`, each a value, the node's error, or why its batch failed. A batch
    /// with a refused item isn't sent again. Batches larger than the rate policy's largest cost are split, or
    /// rejected if the policy says so.
    ///
    /// - Throws: What the batch failed with, if nothing was answered at all.
    func callBatch<Value: Decodable & Sendable>(
        _ method: String,
        _ params: [some Encodable & Sendable],
        on node: JSONRPCNode,
        replay: ReplayPolicy = .never,
        waitLimit: Duration = .seconds(60),
        session: URLSession? = nil
    ) async throws -> [Result<Value, any Error>] {
        guard !params.isEmpty else {
            return []
        }

        let policy = node.endpoint.rateScope.policy

        guard let sizes = policy.batches(callCount: params.count) else {
            throw RequestPoolError.notSent(.tooLarge(largestCost: policy.largestCost))
        }

        let calls = params.enumerated().map { RPCRequest(id: $0.offset + 1, method: method, params: $0.element) }
        var start = 0

        let bodies = try sizes.map { size in
            let batch = calls[start ..< start + size]
            start += size
            return (ids: batch.map(\.id), data: try JSONEncoder().encode(Array(batch)))
        }

        let replies = await withTaskGroup(of: (Int, BatchReply<Value>).self) { group in
            for (index, body) in bodies.enumerated() {
                group.addTask {
                    do {
                        let results: [Result<Value, any Error>] = try await post(
                            body.data,
                            to: node,
                            cost: Double(body.ids.count),
                            replay: replay,
                            waitLimit: waitLimit,
                            session: session
                        ) { RPCCodec.settleBatch($0.data, ids: body.ids, endpoint: node.endpoint) }
                        return (index, .success(results))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }

            return await group.reduce(into: [:]) { $0[$1.0] = $1.1 }
        }

        try Task.checkCancellation()
        return try Self.merge(bodies.indices.compactMap { replies[$0] }, sizes: sizes)
    }
}

private typealias BatchReply<Value> = Result<[Result<Value, any Error>], any Error>

private extension RequestChannel {
    /// Joins the results of several batches. Throws the first failure if every batch failed.
    static func merge<Value>(
        _ replies: [BatchReply<Value>],
        sizes: [Int]
    ) throws -> [Result<Value, any Error>] {
        if replies.allSatisfy({ (try? $0.get()) == nil }), let first = replies.first {
            return try first.get()
        }

        return zip(replies, sizes).flatMap { reply, size -> [Result<Value, any Error>] in
            switch reply {
            case let .success(results): results
            case let .failure(error): Array(repeating: .failure(error), count: size)
            }
        }
    }

    func post<Value: Sendable>(
        _ body: Data,
        to node: JSONRPCNode,
        cost: Double = 1,
        replay: ReplayPolicy,
        waitLimit: Duration,
        session: URLSession?,
        log: AttemptLog? = nil,
        read: @Sendable (HTTPReply) -> Attempt<Value>
    ) async throws -> Value {
        let request = tagged(node.request(body: body))
        let transport = HTTPTransport(session: session ?? pool.session)

        return try await schedule(node.endpoint, cost: cost, replay: replay, waitLimit: waitLimit, log: log) {
            let http = await transport.attempt(request, endpoint: node.endpoint)
            return RPCCodec.attempt(http, endpoint: node.endpoint, read: read)
        }
    }
}
