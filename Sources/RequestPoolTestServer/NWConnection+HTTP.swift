import Foundation
import Network

extension NWConnection {
    private static let headEnd = Data("\r\n\r\n".utf8)

    /// Reads one request with `Content-Length` framing; `nil` once the client is gone.
    func receiveRequest(buffer: inout Data) async -> TestRequest? {
        var end = buffer.range(of: Self.headEnd)

        while end == nil {
            guard let data = await receiveData() else {
                return nil
            }

            buffer.append(data)
            end = buffer.range(of: Self.headEnd)
        }

        guard let end else {
            return nil
        }

        let lines = (String(bytes: buffer[..<end.lowerBound], encoding: .utf8) ?? "").components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        var headers: [String: String] = [:]

        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)

            if parts.count == 2 {
                headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }

        let length = headers["content-length"].flatMap(Int.init) ?? 0

        while buffer.distance(from: end.upperBound, to: buffer.endIndex) < length {
            guard let data = await receiveData() else {
                return nil
            }

            buffer.append(data)
        }

        let bodyEnd = buffer.index(end.upperBound, offsetBy: length)
        let body = Data(buffer[end.upperBound ..< bodyEnd])
        buffer = Data(buffer[bodyEnd...])

        guard start.count >= 2 else {
            return nil
        }

        return TestRequest(body: body, headers: headers, method: String(start[0]), path: String(start[1]))
    }

    /// Returns `false` if the connection is gone.
    func send(_ data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            send(content: data, completion: .contentProcessed { continuation.resume(returning: $0 == nil) })
        }
    }

    private func receiveData() async -> Data? {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in
                continuation.resume(returning: data?.isEmpty == false ? data : nil)
            }
        }
    }
}
