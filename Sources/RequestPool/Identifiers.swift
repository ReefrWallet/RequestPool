import CryptoKit
import Foundation

/// A server that requests are sent to; owns the request slots. Usually an origin.
public struct EndpointId: Hashable, Sendable, ExpressibleByStringLiteral {
    /// The name that tells endpoints apart, such as `https://api.example.com`.
    public let value: String

    /// Creates an ID from a name. Equal names are the same endpoint.
    public init(_ value: String) {
        self.value = value
    }

    /// Creates an ID from a string literal.
    public init(stringLiteral value: String) {
        self.init(value)
    }
}

/// Whatever a quota is counted against: an IP, an API key, a project. Can span several endpoints.
public struct ScopeId: Codable, Hashable, Sendable, ExpressibleByStringLiteral {
    /// The name that tells scopes apart. Appears in logs and saved state, so it must not contain a secret.
    public let value: String

    /// Creates an ID from a name without secrets. Equal names share one quota.
    public init(_ value: String) {
        self.value = value
    }

    /// Creates an ID from a string literal without secrets.
    public init(stringLiteral value: String) {
        self.init(value)
    }

    /// A scope tied to a credential. Only a hash of `secret` is kept, so the ID can be logged and stored.
    public init(_ name: String, secret: String) {
        let digest = SHA256.hash(data: Data(secret.utf8)).prefix(8)
        value = name + "#" + digest.map { String(format: "%02x", $0) }.joined()
    }
}

package typealias RequestId = Int
/// Time since the scheduler was created.
package typealias Time = Duration

package extension Duration {
    var inSeconds: Double {
        self / .seconds(1)
    }

    /// Rounded up, so a wake scheduled for a budget to refill never lands just short of it.
    static func roundedUp(seconds: Double) -> Duration {
        .nanoseconds(Int64(min((seconds * 1e9).rounded(.up) + 1, 9e18)))
    }
}
