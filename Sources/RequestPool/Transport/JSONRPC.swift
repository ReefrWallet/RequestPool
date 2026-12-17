import Foundation

/// A JSON-RPC 2.0 server reached by HTTP POST.
public struct JSONRPCNode: Sendable {
    /// Quotas and slots. A batch costs its number of calls and is split at the rate policy's largest cost.
    public let endpoint: RequestEndpoint
    /// Headers added to every request, such as authorization.
    public let headers: [String: String]
    /// Where requests are posted.
    public let url: URL

    /// Creates a node. Without an endpoint, its limits are unknown and batches are split at 20 calls.
    public init(url: URL, headers: [String: String] = [:], endpoint: RequestEndpoint? = nil) {
        self.endpoint = endpoint ?? RequestEndpoint(url: url, rate: .adaptive(largestCost: 20, oversize: .split))
        self.headers = headers
        self.url = url
    }

    func request(body: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpBody = body
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        return request
    }
}

struct RPCRequest<Params: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: Int
    let method: String
    let params: Params
}

/// One reply, with its error if it has one.
struct RPCResponse<Value: Decodable>: Decodable {
    private enum CodingKeys: String, CodingKey {
        case error
        case id
        case result
    }

    /// `nil` if the node couldn't tell which request it answers.
    let id: Int?
    let result: Result<Value, any Error>

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(Int.self, forKey: .id)

        if let error = try container.decodeIfPresent(RPCErrorPayload.self, forKey: .error) {
            result = .failure(error.error)
        } else if container.contains(.result) {
            result = Result { try container.decode(Value.self, forKey: .result) }
                .mapError { TransportError.invalidReply($0.localizedDescription) }
        } else {
            result = .failure(TransportError.invalidReply("neither result nor error"))
        }
    }
}

private struct RPCErrorPayload: Decodable {
    private enum CodingKeys: String, CodingKey {
        case code
        case data
        case message
    }

    let error: JSONRPCError

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        error = try JSONRPCError(
            code: container.decodeIfPresent(Int.self, forKey: .code) ?? 0,
            message: container.decodeIfPresent(String.self, forKey: .message) ?? "unknown error",
            data: container.decodeIfPresent(JSONValue.self, forKey: .data).map { try JSONEncoder().encode($0) }
        )
    }
}

/// Any JSON value, to keep `error.data` whatever it holds.
private enum JSONValue: Codable {
    case array([JSONValue])
    case bool(Bool)
    case null
    case number(Decimal)
    case object([String: JSONValue])
    case string(String)

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Decimal.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = try .object(container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()

        switch self {
        case let .array(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case .null: try container.encodeNil()
        case let .number(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        }
    }
}

/// Reads replies and finds quota errors in them.
enum RPCCodec {
    /// A `Result` whose node error, if any, says whether it is about quota.
    static func marked<Value>(
        _ result: Result<Value, any Error>,
        endpoint: RequestEndpoint
    ) -> Result<Value, any Error> {
        result.mapError { error in
            guard var rpcError = error as? JSONRPCError else {
                return error
            }

            rpcError.quota = endpoint.signal(for: .rpcError(rpcError))
            return rpcError
        }
    }

    /// The refusal a node error describes when it came with an HTTP error status.
    ///
    /// Infura and others explain a spent daily allowance in the body of a 402 or 429.
    static func periodSignal(in reply: HTTPReply, endpoint: RequestEndpoint) -> QuotaSignal? {
        guard let response = try? JSONDecoder().decode(RPCResponse<Bool?>.self, from: reply.data),
              case let .failure(error as JSONRPCError) = response.result,
              let signal = endpoint.signal(for: .rpcError(error)), signal.window == .period else {
            return nil
        }

        return signal
    }

    /// Reinterprets an HTTP attempt as a JSON-RPC one.
    static func attempt<Value: Sendable>(
        _ http: Attempt<HTTPReply>,
        endpoint: RequestEndpoint,
        read: (HTTPReply) -> Attempt<Value>
    ) -> Attempt<Value> {
        switch http.result {
        case let .success(reply):
            return read(reply)

        case let .failure(error):
            switch error {
            case let TransportError.quota(_, reply), let TransportError.status(reply):
                if let signal = periodSignal(in: reply, endpoint: endpoint) {
                    return Attempt(.quota(signal), .failure(TransportError.quota(signal, reply)))
                }

            default:
                break
            }

            return Attempt(http.outcome, .failure(error), isInBand: http.isInBand)
        }
    }

    /// How a single call's result counts.
    static func settle<Value: Sendable>(
        _ result: Result<Value, any Error>,
        endpoint: RequestEndpoint
    ) -> Attempt<Value> {
        let result = marked(result, endpoint: endpoint)

        return switch result {
        case .success:
            Attempt(.success, result)
        case let .failure(error as JSONRPCError):
            Attempt(error.quota.map { .quota($0) } ?? .failed, result, isInBand: true)
        case .failure:
            Attempt(.lost, result)
        }
    }

    static func result<Value: Decodable>(_ data: Data) -> Result<Value, any Error> {
        Result { try JSONDecoder().decode(RPCResponse<Value>.self, from: data) }
            .mapError { TransportError.invalidReply($0.localizedDescription) as any Error }
            .flatMap(\.result)
    }

    /// Reads a reply without giving its result a type.
    static func rawResult(_ data: Data) -> Result<Data, any Error> {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(TransportError.invalidReply("not a JSON object"))
        }

        if let error = object["error"], !(error is NSNull) {
            return result(data).map { (_: Bool?) in Data() }
        }

        guard let result = object["result"] else {
            return .failure(TransportError.invalidReply("neither result nor error"))
        }

        return Result { try JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed) }
    }

    /// Puts a batch's results in the order of `ids`. Any refused item makes the whole attempt a refusal.
    static func settleBatch<Value: Sendable & Decodable>(
        _ data: Data,
        ids: [Int],
        endpoint: RequestEndpoint
    ) -> Attempt<[Result<Value, any Error>]> {
        guard let responses = try? JSONDecoder().decode([RPCResponse<Value>].self, from: data) else {
            // A node without batches answers with a single error.
            let single: Result<Bool?, any Error> = result(data)
            return settle(
                single.flatMap { _ in .failure(TransportError.invalidReply("not a batch")) },
                endpoint: endpoint
            )
        }

        let answers = Dictionary(
            responses.compactMap { response in response.id.map { ($0, response.result) } },
            uniquingKeysWith: { first, _ in first }
        )

        let results = ids.map { id in
            marked(answers[id] ?? .failure(TransportError.invalidReply("no answer to this call")), endpoint: endpoint)
        }

        let quota = results.lazy.compactMap(\.rpcQuota).first

        // The answered items are kept, so the batch is never sent again.
        return Attempt(quota.map { .quota($0) } ?? .success, .success(results), isFinal: true, isInBand: true)
    }
}

private extension Result {
    var rpcQuota: QuotaSignal? {
        if case let .failure(error as JSONRPCError) = self {
            error.quota
        } else {
            nil
        }
    }
}
