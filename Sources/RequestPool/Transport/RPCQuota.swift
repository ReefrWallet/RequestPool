import Foundation

/// Recognizes the quota errors of JSON-RPC node providers.
///
/// A code alone is never enough: Infura uses `-32005` for `eth_getLogs` result caps and query timeouts too.
struct RPCQuota {
    /// Codes that mean quota only together with quota metadata.
    private static let codes: Set<Int> = [-32_005, -32_007, -32_008, -32_011]

    private static let delayKeys = ["backoff_seconds", "retry_after"]
    private static let metadataKeys: Set<String> = ["allowed_rps", "backoff_seconds", "current_rps", "retry_after"]

    /// A longer allowance ran out, so a lower rate wouldn't help.
    private static let periodPhrases = [
        "daily limit",
        "daily request count exceeded", // Infura
        "daily request limit",
        "monthly capacity limit", // Alchemy
        "monthly limit"
    ]

    /// About the query, not the rate.
    private static let queryPhrases = [
        "block range",
        "log response size",
        "query returned more than", // Infura
        "query timeout"
    ]

    private static let ratePhrases = [
        "compute units per second", // Alchemy
        "rate limit",
        "rate-limit",
        "request limit", // QuickNode
        "request rate", // Infura
        "too many requests"
    ]

    let allowedRate: Double?
    let end: QuotaSignal.End
    let isPeriod: Bool

    init?(_ error: JSONRPCError) {
        let message = error.message.lowercased()

        func contains(_ phrases: [String]) -> Bool {
            phrases.contains { message.contains($0) }
        }

        guard !contains(Self.queryPhrases) else {
            return nil
        }

        let metadata = Self.metadata(error.data)
        isPeriod = contains(Self.periodPhrases)

        guard isPeriod || error.code == 429 || contains(Self.ratePhrases)
            || Self.codes.contains(error.code) && !Self.metadataKeys.isDisjoint(with: metadata.keys) else {
            return nil
        }

        let rate = (metadata["allowed_rps"] as? NSNumber)?.doubleValue
        allowedRate = rate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let seconds = Self.delayKeys.lazy.compactMap { (metadata[$0] as? NSNumber)?.doubleValue }.first
        end = seconds.map { QuotaSignal.End(seconds: $0) } ?? .unknown
    }

    /// Infura nests its metadata in `rate`.
    private static func metadata(_ data: Data?) -> [String: Any] {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }

        return object.merging(object["rate"] as? [String: Any] ?? [:]) { outer, _ in outer }
    }
}

extension QuotaSignal.End {
    /// Longer delays are taken for garbage rather than honored.
    private static let longest = 366.0 * 24 * 3_600

    /// A delay a server asked for, or ``unknown`` if it makes no sense.
    init(seconds: Double) {
        self = (0 ... Self.longest).contains(seconds) ? .after(.seconds(seconds)) : .unknown
    }
}
