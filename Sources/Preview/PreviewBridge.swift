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
