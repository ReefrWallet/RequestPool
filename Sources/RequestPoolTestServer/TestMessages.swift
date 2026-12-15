import Foundation

/// A request as the server received it.
public struct TestRequest: Sendable {
    /// The body.
    public let body: Data
    /// Headers, with lowercase names.
    public let headers: [String: String]
    /// The HTTP method.
    public let method: String
    /// The path and query.
    public let path: String

    /// The `method` of a JSON-RPC call, or of the first one in a batch.
    public var rpcMethod: String? {
        rpcCalls.first?["method"] as? String
    }

    /// Number of JSON-RPC calls in the body.
    public var rpcCallCount: Int {
        rpcCalls.count
    }

    var rpcCalls: [[String: Any]] {
        switch try? JSONSerialization.jsonObject(with: body) {
        case let calls as [[String: Any]]: calls
        case let call as [String: Any]: [call]
        default: []
        }
    }

    var isRPCBatch: Bool {
        (try? JSONSerialization.jsonObject(with: body)) is [Any]
    }
}

/// What the server answers.
public struct TestReply: Sendable {
    /// The body.
    public var body: Data
    /// How long to wait before answering.
    public var delay: Duration
    /// Headers besides the length.
    public var headers: [String: String]
    /// The HTTP status; `nil` closes the connection without a reply.
    public var status: Int?

    /// Creates a reply with a text body.
    public init(status: Int? = 200, headers: [String: String] = [:], body: String = "", delay: Duration = .zero) {
        self.body = Data(body.utf8)
        self.delay = delay
        self.headers = headers
        self.status = status
    }

    /// The same reply, sent later.
    public func delayed(by delay: Duration) -> TestReply {
        var reply = self
        reply.delay = delay
        return reply
    }

    var encoded: Data {
        var text = "HTTP/1.1 \(status ?? 0) Test\r\nContent-Length: \(body.count)\r\n"
        headers.sorted { $0.key < $1.key }.forEach { text += "\($0): \($1)\r\n" }
        return Data((text + "\r\n").utf8) + body
    }
}

/// Replies real providers give.
public extension TestReply {
    /// HTTP 418, as Blockfrost answers a banned address.
    static let banned = TestReply(status: 418, body: "banned")
    /// The connection closes without a reply.
    static let dropped = TestReply(status: nil)
    /// An empty success.
    static let ok = TestReply()

    /// HTTP 402, as Blockfrost answers once a project's daily requests are used up.
    static let allowanceSpent = TestReply(status: 402, body: "daily limit")

    /// Status 200 with a refusal inside, as Etherscan does.
    static func etherscanRefusal(_ message: String = "Max calls per sec rate limit reached (3/sec)") -> TestReply {
        TestReply(body: #"{"status":"0","message":"NOTOK","result":"\#(message)"}"#)
    }

    /// Answers every call of a JSON-RPC request with the same result, given as JSON.
    static func rpcResult(_ result: String, to request: TestRequest) -> TestReply {
        rpc(request) { _ in #""result":\#(result)"# }
    }

    /// Answers every call of a JSON-RPC request with the same error. `data` is JSON.
    static func rpcError(code: Int, message: String, data: String? = nil, to request: TestRequest) -> TestReply {
        rpc(request) { _ in rpcErrorMember(code: code, message: message, data: data) }
    }

    /// Answers each call of a JSON-RPC request with its own members, such as `"result":1`.
    static func rpc(_ request: TestRequest, member: (_ index: Int) -> String) -> TestReply {
        let replies = request.rpcCalls.enumerated().map { index, call in
            #"{"jsonrpc":"2.0","id":\#(call["id"] as? Int ?? 0),\#(member(index))}"#
        }

        let body = request.isRPCBatch ? "[" + replies.joined(separator: ",") + "]" : replies.first ?? ""
        return TestReply(headers: ["Content-Type": "application/json"], body: body)
    }

    /// The `error` member of a JSON-RPC reply.
    static func rpcErrorMember(code: Int, message: String, data: String? = nil) -> String {
        let data = data.map { #","data":\#($0)"# } ?? ""
        return #""error":{"code":\#(code),"message":"\#(message)"\#(data)}"#
    }

    /// HTTP 429, with `Retry-After` in seconds if given.
    static func throttled(retryAfter: Int? = nil) -> TestReply {
        TestReply(status: 429, headers: retryAfter.map { ["Retry-After": "\($0)"] } ?? [:])
    }

    /// HTTP 503, with `Retry-After` in seconds if given.
    static func unavailable(retryAfter: Int? = nil) -> TestReply {
        TestReply(status: 503, headers: retryAfter.map { ["Retry-After": "\($0)"] } ?? [:])
    }
}

/// One request in the server's log. Times are seconds since the server was created.
public struct LogEntry: Codable, Equatable, Sendable {
    /// When the request had been read.
    public let arrival: Double
    /// The channel, if the client tags its requests.
    public let channel: String?
    /// Requests being handled at its arrival, itself included.
    public let concurrency: Int
    /// When the answer was ready.
    public let finish: Double
    /// Whether a limit refused it.
    public let isRefused: Bool
    /// The HTTP method.
    public let method: String
    /// The path and query.
    public let path: String
    /// The priority, if the client tags its requests.
    public let priority: String?
    /// The HTTP status; `nil` if the connection was closed instead.
    public let status: Int?
}
