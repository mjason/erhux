import Foundation
import Network

struct PreviewPage: Sendable {
    let url: URL
    let cookieName: String
    let cookieValue: String
}

@available(macOS 26, iOS 26, *)
enum PreviewBridge {
    private struct Fetch: Encodable {
        let path: Data
        let head: Bool
    }

    private struct Resource: Decodable {
        let status: Int
        let mime: String
        let size: UInt64
    }

    static func run(entry: Data, stream: ErhuOperationStream, ready: (PreviewPage) -> Void) async throws {
        let server = try LocalPreviewHTTP()
        defer { server.stop() }
        let page = try await server.start(entry: entry)
        try await stream.send(.accept)
        ready(page)

        var requests = server.requests.makeAsyncIterator()
        while true {
            // Keep one read pending between requests so a remote close stops the preview even when idle.
            let nextResponse = Task {
                do { return try await stream.next() }
                catch { server.stop(); throw error }
            }
            defer { nextResponse.cancel() }
            guard let request = await requests.next() else {
                try Task.checkCancellation()
                do { _ = try await nextResponse.value }
                catch ErhuError.disconnected { return }
                throw ErhuError.unexpectedFrame
            }
            try Task.checkCancellation()
            defer { request.connection.cancel() }
            let path = request.path.isEmpty ? entry : request.path
            try await stream.sendJSON(.fetch, Fetch(path: path, head: request.head))
            let start = try await nextResponse.value
            guard start.kind == .resource else { throw ErhuError.unexpectedFrame }
            let resource = try JSONDecoder().decode(Resource.self, from: start.payload)
            guard resource.status == 200 || (resource.status == 404 && resource.size == 0) else {
                throw ErhuError.invalidFrame
            }

            var localOpen = true
            do {
                try await request.reply(status: resource.status, mime: resource.mime, size: resource.size)
            } catch {
                localOpen = false
            }
            if resource.status == 200 && !request.head {
                var remaining = resource.size
                while remaining > 0 {
                    let frame = try await stream.next()
                    guard frame.kind == .data, !frame.payload.isEmpty,
                          frame.payload.count <= remaining else { throw ErhuError.invalidFrame }
                    remaining -= UInt64(frame.payload.count)
                    if localOpen {
                        do { try await request.connection.sendBytes(frame.payload) }
                        catch { localOpen = false }
                    }
                }
            }
            if localOpen { try? await request.connection.sendBytes(Data(), finish: true) }
        }
    }
}

private final class LocalPreviewHTTP: @unchecked Sendable {
    let requests: AsyncStream<PreviewHTTPRequest>
    private let yieldRequest: AsyncStream<PreviewHTTPRequest>.Continuation
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.erhux.preview")
    private let cookieName = "preview-" + UUID().uuidString.lowercased()
    private let secret = UUID().uuidString + UUID().uuidString
    private var handledStart = false
    private var clients: [ObjectIdentifier: NWConnection] = [:]

    init() throws {
        (requests, yieldRequest) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(32))
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(entry: Data) async throws -> PreviewPage {
        let port: NWEndpoint.Port = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self, !self.handledStart else { return }
                        switch state {
                        case .ready:
                            self.handledStart = true
                            if let port = self.listener.port {
                                continuation.resume(returning: port)
                            } else {
                                continuation.resume(throwing: ErhuError.disconnected)
                            }
                        case .failed(let error):
                            self.handledStart = true
                            continuation.resume(throwing: error)
                        case .cancelled:
                            self.handledStart = true
                            continuation.resume(throwing: CancellationError())
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    listener.start(queue: queue)
                }
            }
        } onCancel: {
            stop()
        }
        let encoded = entry.map { String(format: "%%%02X", $0) }.joined()
        guard let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(encoded)") else { throw ErhuError.invalidFrame }
        return PreviewPage(url: url, cookieName: cookieName, cookieValue: secret)
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 40, let port = listener.port else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        clients[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.clients.removeValue(forKey: id)
            default: break
            }
        }
        connection.start(queue: queue)
        let parse = Task { [yieldRequest, cookieName, secret] in
            do {
                let request = try await PreviewHTTPRequest.parse(connection, port: port.rawValue,
                                                                 cookie: "\(cookieName)=\(secret)")
                if case .enqueued = yieldRequest.yield(request) {} else { connection.cancel() }
            } catch {
                let status: String
                switch error {
                case PreviewHTTPError.forbidden: status = "403 Forbidden"
                case PreviewHTTPError.notFound: status = "404 Not Found"
                default: status = "400 Bad Request"
                }
                try? await connection.sendBytes(Data("HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                               finish: true)
                connection.cancel()
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(8))
            // Only cancel a client stuck receiving its HTTP headers. Resource transfer is independent.
            if !parse.isCancelled { parse.cancel() }
        }
    }

    func stop() {
        yieldRequest.finish()
        queue.async { [self] in
            listener.cancel()
            clients.values.forEach { $0.cancel() }
            clients.removeAll()
        }
    }
}

private enum PreviewHTTPError: Error { case forbidden, notFound }

private struct PreviewHTTPRequest: Sendable {
    let connection: NWConnection
    let path: Data
    let head: Bool

    static func parse(_ connection: NWConnection, port: UInt16, cookie: String) async throws -> Self {
        var bytes = Data()
        let separator = Data([13, 10, 13, 10])
        while bytes.range(of: separator) == nil {
            guard bytes.count < 16_384 else { throw ErhuError.invalidFrame }
            try Task.checkCancellation()
            bytes.append(try await connection.readBytes())
        }
        guard let end = bytes.range(of: separator)?.lowerBound,
              let header = String(data: bytes[..<end], encoding: .utf8) else { throw ErhuError.invalidFrame }
        let lines = header.components(separatedBy: "\r\n")
        guard let first = lines.first else { throw ErhuError.invalidFrame }
        let parts = first.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "GET" || parts[0] == "HEAD",
              parts[2] == "HTTP/1.1", parts[1].hasPrefix("/"), !parts[1].hasPrefix("//") else {
            throw ErhuError.invalidFrame
        }
        var host: String?
        var cookies: [String] = []
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            guard pair.count == 2 else { throw ErhuError.invalidFrame }
            switch pair[0].lowercased() {
            case "host":
                guard host == nil else { throw ErhuError.invalidFrame }
                host = pair[1].trimmingCharacters(in: .whitespaces)
            case "cookie":
                cookies += pair[1].split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            default: break
            }
        }
        guard host == "127.0.0.1:\(port)", cookies.contains(cookie) else { throw PreviewHTTPError.forbidden }
        let target = parts[1].prefix { $0 != "?" }
        let path = try decodePath(Array(target.utf8.dropFirst()))
        return Self(connection: connection, path: path, head: parts[0] == "HEAD")
    }

    private static func decodePath(_ bytes: [UInt8]) throws -> Data {
        var decoded = Data()
        var index = 0
        while index < bytes.count {
            if bytes[index] == 37 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) else { throw ErhuError.invalidFrame }
                decoded.append((high << 4) | low)
                index += 3
            } else {
                decoded.append(bytes[index])
                index += 1
            }
        }
        if decoded.last == 47 { decoded.removeLast() }
        do { try _ = TransferPath.components(decoded) }
        catch { throw PreviewHTTPError.notFound }
        return decoded
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: return byte - 48
        case 65...70: return byte - 55
        case 97...102: return byte - 87
        default: return nil
        }
    }

    func reply(status: Int, mime: String, size: UInt64) async throws {
        let validMIME = !mime.isEmpty && mime.utf8.allSatisfy { $0 >= 32 && $0 < 127 }
        let type = validMIME ? mime : "application/octet-stream"
        let text = status == 200 ? "200 OK" : "404 Not Found"
        let headers = [
            "HTTP/1.1 \(text)",
            "Content-Type: \(type)",
            "Content-Length: \(size)",
            "Cache-Control: no-store",
            "Connection: close",
            "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'self' data: blob:; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; connect-src 'self'; object-src 'none'; form-action 'none'; frame-ancestors 'none'",
            "", ""
        ].joined(separator: "\r\n")
        try await connection.sendBytes(Data(headers.utf8))
    }
}

private extension NWConnection {
    func readBytes() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(throwing: ErhuError.disconnected) }
                }
            }
        } onCancel: {
            cancel()
        }
    }

    func sendBytes(_ bytes: Data, finish: Bool = false) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                send(content: bytes, contentContext: finish ? .finalMessage : .defaultMessage, isComplete: true,
                     completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
            }
        } onCancel: {
            cancel()
        }
    }
}
