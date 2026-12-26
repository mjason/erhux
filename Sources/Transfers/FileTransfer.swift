import Darwin
import Foundation

enum TransferPath {
    static func validateName(_ bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= 255, !bytes.contains(0), !bytes.contains(47),
              bytes != Data([46]), bytes != Data([46, 46]) else {
            throw ErhuError.server(String(localized: "The server provided an invalid filename."))
        }
    }

    static func components(_ path: Data) throws -> [Data] {
        if path.isEmpty { return [] }
        let parts = path.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
        try parts.forEach(validateName)
        return parts
    }

    static func withCString<T>(_ bytes: Data, _ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
        var terminated = bytes.map { CChar(bitPattern: $0) }
        terminated.append(0)
        return try terminated.withUnsafeBufferPointer { try body($0.baseAddress!) }
    }

    static func bytes(of url: URL) throws -> Data {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileReadInvalidFileName) }
            return Data(bytes: path, count: strlen(path))
        }
    }

    static func appending(_ name: Data, to path: Data) -> Data {
        path + Data([47]) + name
    }

    static func checked(_ status: Int32) throws {
        guard status != -1 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

@available(macOS 26, iOS 26, *)
enum FileTransfer {
    private struct Entry: Codable, Sendable {
        enum Kind: String, Codable { case file, directory, symlink }
        let path: Data
        let kind: Kind
        var size: UInt64?
        var target: Data?
    }

    private struct Name: Encodable { let name: Data }
    typealias Progress = @Sendable (String) -> Void

    static func download(_ name: Data, into folder: URL, from stream: ErhuOperationStream,
                         progress: Progress) async throws {
        try await download(name, into: folder, from: stream, sendAccept: true, sendDone: true, progress: progress)
    }

    /// Client-initiated download directly from the active workspace (replaces running `erhu-get` in the shell).
    static func downloadWorkspace(
        path: String, into folder: URL, remote: ReviewRemote, progress: Progress
    ) async throws {
        let leaf = (path as NSString).lastPathComponent
        let nameData = Data(leaf.utf8)
        try TransferPath.validateName(nameData)
        let tunnel = remote.profile.makeTunnel()
        defer { withExtendedLifetime(tunnel) {} }
        let stream = try await ErhuOperationStream(tunnel.openStream())
        let req = ReviewRemote.Request(
            client: remote.client, op: "download", cwd: remote.root, path: path, base: "HEAD",
            previous: "", original: 0, port: 0, dir: nil, destination: nil, overwrite: nil)
        let header = try JSONEncoder().encode(req)
        try await stream.send(.workspace, remote.token + header, finish: true)
        try await download(nameData, into: folder, from: stream, sendAccept: false, sendDone: false, progress: progress)
    }

    /// Client-initiated upload directly into a workspace directory (replaces running `erhu-put` in the shell).
    static func uploadWorkspace(
        item: URL, intoDirectory directory: String, overwrite: Bool = false, remote: ReviewRemote,
        progress: Progress
    ) async throws {
        let scoped = item.startAccessingSecurityScopedResource()
        defer { if scoped { item.stopAccessingSecurityScopedResource() } }
        let rawPath = try TransferPath.bytes(of: item)
        guard let leafBytes = rawPath.split(separator: 47).last else { throw CocoaError(.fileReadInvalidFileName) }
        let leafData = Data(leafBytes)
        try TransferPath.validateName(leafData)
        guard let leafName = String(data: leafData, encoding: .utf8) else { throw CocoaError(.fileReadInvalidFileName) }

        let tunnel = remote.profile.makeTunnel()
        defer { withExtendedLifetime(tunnel) {} }
        let stream = try await ErhuOperationStream(tunnel.openStream())
        let req = ReviewRemote.Request(
            client: remote.client, op: "upload", cwd: remote.root, path: directory, base: "HEAD",
            previous: "", original: 0, port: 0, dir: nil, destination: leafName, overwrite: overwrite)
        let header = try JSONEncoder().encode(req)
        try await stream.send(.workspace, remote.token + header)
        let ack = try await stream.next()
        guard ack.kind == .accept, ack.payload.isEmpty else { throw ErhuError.unexpectedFrame }
        try await uploadEntry(in: AT_FDCWD, name: rawPath, relative: Data(), to: stream, progress: progress)
        try await stream.send(.done, finish: true)
        let reply = try await stream.next()
        guard reply.kind == .done, reply.payload.isEmpty else { throw ErhuError.unexpectedFrame }
    }

    private static func download(_ name: Data, into folder: URL, from stream: ErhuOperationStream,
                                 sendAccept: Bool, sendDone: Bool, progress: Progress) async throws {
        try TransferPath.validateName(name)
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        let folderPath = try TransferPath.bytes(of: folder)
        let destination = TransferPath.appending(name, to: folderPath)
        var existing = stat()
        if TransferPath.withCString(destination, { lstat($0, &existing) }) == 0 {
            throw CocoaError(.fileWriteFileExists)
        }

        let stage = folder.appendingPathComponent(".erhux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }

        let root = try TransferPath.bytes(of: stage.appendingPathComponent("payload"))
        var seen: [Data: Entry.Kind] = [:]
        if sendAccept {
            try await stream.send(.accept)
        }
        while true {
            try Task.checkCancellation()
            let frame = try await stream.next()
            if frame.kind == .done {
                guard frame.payload.isEmpty, !seen.isEmpty else { throw ErhuError.invalidFrame }
                break
            }
            guard frame.kind == .entry else { throw ErhuError.unexpectedFrame }
            let entry = try JSONDecoder().decode(Entry.self, from: frame.payload)
            let components = try TransferPath.components(entry.path)
            guard seen[entry.path] == nil, seen.isEmpty == components.isEmpty else { throw ErhuError.invalidFrame }
            if !components.isEmpty {
                let parent = entry.path.lastIndex(of: 47).map { Data(entry.path.prefix(upTo: $0)) } ?? Data()
                guard seen[parent] == .directory else { throw ErhuError.invalidFrame }
            }

            let path = components.isEmpty ? root : TransferPath.appending(entry.path, to: root)
            let display = components.last.map { String(decoding: $0, as: UTF8.self) } ?? String(decoding: name, as: UTF8.self)
            switch entry.kind {
            case .directory:
                guard entry.target == nil, entry.size == nil else { throw ErhuError.invalidFrame }
                try TransferPath.checked(TransferPath.withCString(path) { mkdir($0, 0o700) })
            case .file:
                guard let size = entry.size, entry.target == nil else { throw ErhuError.invalidFrame }
                try await receiveFile(path, size: size, display: display, from: stream, progress: progress)
            case .symlink:
                guard let target = entry.target, !target.isEmpty, !target.contains(0), entry.size == nil else {
                    throw ErhuError.invalidFrame
                }
                try TransferPath.checked(TransferPath.withCString(target) { targetPath in
                    TransferPath.withCString(path) { symlink(targetPath, $0) }
                })
            }
            seen[entry.path] = entry.kind
        }
        try Task.checkCancellation()
        try TransferPath.checked(TransferPath.withCString(root) { from in
            TransferPath.withCString(destination) { renameatx_np(AT_FDCWD, from, AT_FDCWD, $0, UInt32(RENAME_EXCL)) }
        })
        if sendDone {
            try await stream.send(.done, finish: true)
        }
    }

    private static func receiveFile(_ path: Data, size: UInt64, display: String, from stream: ErhuOperationStream,
                                    progress: Progress) async throws {
        let fd = TransferPath.withCString(path) { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
        try TransferPath.checked(fd)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var received: UInt64 = 0
        var lastUpdate = ContinuousClock.now
        progress(display)
        while received < size {
            try Task.checkCancellation()
            let frame = try await stream.next()
            let count = UInt64(frame.payload.count)
            guard frame.kind == .data, count > 0, count <= size - received else { throw ErhuError.invalidFrame }
            try file.write(contentsOf: frame.payload)
            received += count
            if lastUpdate.duration(to: .now) >= .milliseconds(250) || received == size {
                progress("\(display) · \(received.formatted()) / \(size.formatted()) B")
                lastUpdate = .now
            }
        }
        try file.close()
    }

    static func upload(_ item: URL, to stream: ErhuOperationStream, progress: Progress) async throws {
        let scoped = item.startAccessingSecurityScopedResource()
        defer { if scoped { item.stopAccessingSecurityScopedResource() } }
        let path = try TransferPath.bytes(of: item)
        guard let name = path.split(separator: 47).last else { throw CocoaError(.fileReadInvalidFileName) }
        try TransferPath.validateName(Data(name))
        try await stream.sendJSON(.accept, Name(name: Data(name)))
        try await uploadEntry(in: AT_FDCWD, name: path, relative: Data(), to: stream, progress: progress)
        try await stream.send(.done, finish: true)
        let reply = try await stream.next()
        guard reply.kind == .done, reply.payload.isEmpty else { throw ErhuError.unexpectedFrame }
    }

    private static func uploadEntry(in parent: Int32, name: Data, relative: Data,
                                    to stream: ErhuOperationStream, progress: Progress) async throws {
        try Task.checkCancellation()
        var info = stat()
        try TransferPath.checked(TransferPath.withCString(name) { fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) })
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            let fd = TransferPath.withCString(name) { openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
            try TransferPath.checked(fd)
            guard let directory = fdopendir(fd) else {
                Darwin.close(fd)
                throw POSIXError(.EIO)
            }
            defer { closedir(directory) }
            try await stream.sendJSON(.entry, Entry(path: relative, kind: .directory))
            while let child = try nextName(in: directory) {
                let childRelative = relative.isEmpty ? child : TransferPath.appending(child, to: relative)
                try await uploadEntry(in: dirfd(directory), name: child, relative: childRelative,
                                      to: stream, progress: progress)
            }
        case S_IFLNK:
            var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = TransferPath.withCString(name) { link in
                buffer.withUnsafeMutableBytes { readlinkat(parent, link, $0.baseAddress!, $0.count) }
            }
            guard count > 0, count < buffer.count else { throw POSIXError(.EIO) }
            try await stream.sendJSON(.entry, Entry(path: relative, kind: .symlink, target: Data(buffer.prefix(count))))
        case S_IFREG:
            let fd = TransferPath.withCString(name) { openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
            try TransferPath.checked(fd)
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try TransferPath.checked(fstat(fd, &info))
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw POSIXError(.EINVAL) }
            let size = UInt64(info.st_size)
            try await stream.sendJSON(.entry, Entry(path: relative, kind: .file, size: size))
            let display = String(decoding: name.split(separator: 47).last ?? name[...], as: UTF8.self)
            progress(display)
            var sent: UInt64 = 0
            var lastUpdate = ContinuousClock.now
            while sent < size {
                try Task.checkCancellation()
                let limit = Int(min(size - sent, UInt64(ErhuFrame.maxPayload)))
                guard let data = try file.read(upToCount: limit), !data.isEmpty else { throw POSIXError(.EIO) }
                try await stream.send(.data, data)
                sent += UInt64(data.count)
                if lastUpdate.duration(to: .now) >= .milliseconds(250) || sent == size {
                    progress("\(display) · \(sent.formatted()) / \(size.formatted()) B")
                    lastUpdate = .now
                }
            }
        default:
            throw ErhuError.server(String(localized: "Special files can’t be uploaded."))
        }
    }

    private static func nextName(in directory: UnsafeMutablePointer<DIR>) throws -> Data? {
        while true {
            errno = 0
            guard let raw = readdir(directory) else {
                if errno != 0 { try TransferPath.checked(-1) }
                return nil
            }
            let length = Int(raw.pointee.d_namlen)
            let name = withUnsafeBytes(of: raw.pointee.d_name) { Data($0.prefix(length)) }
            if name == Data([46]) || name == Data([46, 46]) { continue }
            try TransferPath.validateName(name)
            return name
        }
    }
}
