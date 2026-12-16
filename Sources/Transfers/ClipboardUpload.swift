import Foundation
import Network
#if os(iOS)
import UIKit
#endif

enum ClipboardUpload: Sendable {
    case screenshot(Data)
    case file(URL)

    private static let maxBytes = 20 * 1024 * 1024

    func request(token: Data) throws -> ErhuFrame {
        switch self {
        case .screenshot(let png):
            guard !png.isEmpty, png.count <= Self.maxBytes else {
                throw ErhuError.server(String(localized: "The screenshot is empty or exceeds 20 MiB."))
            }
            return ErhuFrame(kind: .clipboardUpload, payload: token)
        case .file(let url):
            let name = url.lastPathComponent
            guard !name.isEmpty, name.utf8.count <= 255, name != ".", name != "..",
                  !name.contains("/"), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw ErhuError.server(String(localized: "Invalid clipboard filename."))
            }
            var payload = token
            payload.append(contentsOf: name.utf8)
            return ErhuFrame(kind: .clipboardFileUpload, payload: payload)
        }
    }

    @available(macOS 26, iOS 26, *)
    func send(to stream: ErhuOperationStream) async throws {
        switch self {
        case .screenshot(let png):
            for offset in stride(from: 0, to: png.count, by: ErhuFrame.maxPayload) {
                try Task.checkCancellation()
                let end = min(offset + ErhuFrame.maxPayload, png.count)
                try await stream.send(.data, png.subdata(in: offset..<end))
            }
        case .file(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw ErhuError.server(String(localized: "Only regular files can be uploaded from the clipboard."))
            }
            guard let size = values.fileSize, size <= Self.maxBytes else {
                throw ErhuError.server(String(localized: "The file exceeds 20 MiB."))
            }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var bytesSent = 0
            while let chunk = try file.read(upToCount: ErhuFrame.maxPayload), !chunk.isEmpty {
                try Task.checkCancellation()
                bytesSent += chunk.count
                guard bytesSent <= Self.maxBytes else {
                    throw ErhuError.server(String(localized: "The file exceeds 20 MiB."))
                }
                try await stream.send(.data, chunk)
            }
        }
    }

    @available(macOS 26, iOS 26, *)
    func upload(to profile: ServerProfile, token: Data) async throws -> String {
        let request = try request(token: token)
        return try await withThrowingTaskGroup(of: String.self) { tasks in
            tasks.addTask { [profile] in
                // The daemon allows one client-initiated stream per connection.
                let tunnel = profile.makeTunnel()
                defer { withExtendedLifetime(tunnel) {} }
                let stream = try await ErhuOperationStream(tunnel.openStream())
                try await stream.send(request.kind, request.payload)
                let accepted = try await stream.next()
                if accepted.kind == .error {
                    throw ErhuError.server(String(decoding: accepted.payload, as: UTF8.self))
                }
                guard accepted.kind == .accept, accepted.payload.isEmpty else { throw ErhuError.unexpectedFrame }
                try await self.send(to: stream)
                try await stream.send(.done, finish: true)
                let reply = try await stream.next()
                guard reply.kind == .done, let path = String(data: reply.payload, encoding: .utf8),
                      path.hasPrefix("/"),
                      !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                    throw ErhuError.unexpectedFrame
                }
                return path
            }
            tasks.addTask {
                try await Task.sleep(for: .seconds(30))
                throw ErhuError.timeout
            }
            defer { tasks.cancelAll() }
            guard let path = try await tasks.next() else { throw ErhuError.disconnected }
            return path
        }
    }
}

#if os(iOS)
extension ClipboardUpload {
    nonisolated static func image(_ image: UIImage) async throws -> ClipboardUpload {
        try Task.checkCancellation()
        guard let data = image.pngData(), !data.isEmpty, data.count <= maxBytes else {
            throw ErhuError.server(String(localized: "The image couldn’t be converted to PNG or exceeds 20 MiB."))
        }
        return .screenshot(data)
    }
}
#endif
