import Foundation
import Synchronization

/// Makes one HTTP attempt and says what it means for scheduling.
struct HTTPTransport {
    /// Learns whether any part of a request left the device.
    private final class SendMonitor: NSObject, URLSessionTaskDelegate {
        private let wasSentFlag = Mutex(true)

        /// `true` unless the metrics prove otherwise.
        var wasSent: Bool {
            wasSentFlag.withLock { $0 }
        }

        func urlSession(_: URLSession, task _: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            // A cache lookup has a start date too, but sends nothing.
            let wasSent = metrics.transactionMetrics.contains {
                $0.requestStartDate != nil && $0.resourceFetchType != .localCache
            }

            wasSentFlag.withLock { $0 = wasSent }
        }
    }

    let session: URLSession

    func attempt(_ request: URLRequest, endpoint: RequestEndpoint) async -> Attempt<HTTPReply> {
        let monitor = SendMonitor()

        do {
            let (data, response) = try await session.data(for: request, delegate: monitor)

            guard let response = response as? HTTPURLResponse else {
                return Attempt(.lost, .failure(TransportError.invalidReply("not an HTTP reply")))
            }

            return Self.read(HTTPReply(data: data, response: response), endpoint: endpoint)
        } catch {
            let outcome = monitor.wasSent ? AttemptOutcome.lost : .unreachable

            if Task.isCancelled {
                return Attempt(outcome, .failure(RequestPoolError.interrupted(.cancelled)))
            }

            let error = error as? URLError ?? URLError(.unknown)
            return Attempt(outcome, .failure(TransportError.connection(error, wasSent: monitor.wasSent)))
        }
    }

    private static func read(_ reply: HTTPReply, endpoint: RequestEndpoint) -> Attempt<HTTPReply> {
        let isSuccess = (200 ..< 300).contains(reply.status)

        if let signal = endpoint.signal(for: .http(reply)) {
            return Attempt(.quota(signal), .failure(TransportError.quota(signal, reply)), isInBand: isSuccess)
        }

        guard !isSuccess else {
            return Attempt(.success, .success(reply))
        }

        guard reply.status == 503 else {
            return Attempt(.failed, .failure(TransportError.status(reply)))
        }

        let delay: Duration? = if case let .after(delay) = reply.retryAfter {
            delay
        } else {
            nil
        }

        return Attempt(.unavailable(retryAfter: delay), .failure(TransportError.status(reply)))
    }
}
