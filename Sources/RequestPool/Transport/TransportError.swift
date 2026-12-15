import Foundation
import Synchronization

/// A request that was sent, or tried to be, and brought no usable result.
public enum TransportError: Error, Sendable {
    /// The connection failed. `wasSent` is `false` only if no part of the request left this device.
    case connection(URLError, wasSent: Bool)
    /// The reply can't be read.
    case invalidReply(String)
    /// Refused for quota, by status or in the body.
    case quota(QuotaSignal, HTTPReply)
    /// A status other than 2xx that isn't about quota.
    case status(HTTPReply)
}

extension TransportError: LocalizedError {
    /// A description without URLs, which may contain API keys.
    public var errorDescription: String? {
        switch self {
        case let .connection(error, _): error.localizedDescription
        case let .invalidReply(reason): "The server sent an unreadable reply: \(reason)"
        case let .quota(_, reply): "The server refused the request for quota (HTTP \(reply.status))."
        case let .status(reply): "The server replied with HTTP \(reply.status)."
        }
    }
}

/// An `error` object from a JSON-RPC reply, unchanged.
public struct JSONRPCError: Error, Equatable, Sendable {
    /// The node's error code.
    public let code: Int
    /// The JSON of `error.data`, if any.
    public let data: Data?
    /// The node's message.
    public let message: String
    /// Set if the error is a quota refusal.
    public internal(set) var quota: QuotaSignal?

    /// Creates an error, for example to test a classifier.
    public init(code: Int, message: String, data: Data? = nil) {
        self.code = code
        self.data = data
        self.message = message
    }
}

extension JSONRPCError: LocalizedError {
    /// The node's message and code.
    public var errorDescription: String? {
        "\(message) (\(code))"
    }
}

/// Every attempt of one request, so a caller can tell whether an earlier one may have arrived.
///
/// A submission that got HTTP 503 and then "nonce too low" may have landed the first time.
public final class AttemptLog: Sendable {
    private let state = Mutex<[AttemptOutcome]>([])

    /// Creates an empty log for one request.
    public init() {}

    /// How each attempt ended, in order. Empty if the request was never handed to the transport.
    public var outcomes: [AttemptOutcome] {
        state.withLock { $0 }
    }

    func append(_ outcome: AttemptOutcome) {
        state.withLock { $0.append(outcome) }
    }
}
