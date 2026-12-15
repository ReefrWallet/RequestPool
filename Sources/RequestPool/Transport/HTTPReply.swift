import Foundation

/// A complete HTTP reply of any status.
public struct HTTPReply: Sendable {
    /// The body.
    public let data: Data
    /// Status and headers.
    public let response: HTTPURLResponse

    /// Creates a reply, for example to test a classifier.
    public init(data: Data, response: HTTPURLResponse) {
        self.data = data
        self.response = response
    }

    /// The HTTP status code.
    public var status: Int {
        response.statusCode
    }

    /// When `Retry-After` allows the next request; ``QuotaSignal/End/unknown`` if it is missing or invalid.
    public var retryAfter: QuotaSignal.End {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else {
            return .unknown
        }

        if let seconds = Double(value) {
            return QuotaSignal.End(seconds: seconds)
        }

        guard let date = Self.date(value) else {
            return .unknown
        }

        // The server's own clock, so that ours may be wrong.
        let now = response.value(forHTTPHeaderField: "Date").flatMap(Self.date) ?? Date()
        return QuotaSignal.End(seconds: max(0, date.timeIntervalSince(now)))
    }

    private static func date(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        return formatter.date(from: value)
    }
}
