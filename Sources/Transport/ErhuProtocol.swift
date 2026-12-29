import Foundation

enum ErhuError: LocalizedError {
    case invalidProfile
    case invalidToken
    case invalidCertificate
    case keychain(OSStatus)
    case invalidFrame
    case unexpectedFrame
    case disconnected
    case timeout
    case takenOver
    case sessionBusy
    case resumeExpired
    case nativeStatusLost
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidProfile: String(localized: "Enter a hostname or IP address and a valid UDP port.")
        case .invalidToken: String(localized: "The access token must contain 64 hexadecimal digits.")
        case .invalidCertificate: String(localized: "Couldn’t read the CA certificate. Choose the server’s ca.pem or DER certificate.")
        case .keychain(let status): String(localized: "Keychain operation failed (\(status)).")
        case .invalidFrame: String(localized: "Received an invalid Erhu frame.")
        case .unexpectedFrame: String(localized: "Received an unexpected Erhu message for the current connection state.")
        case .disconnected: String(localized: "The remote connection closed.")
        case .timeout: String(localized: "Connection timed out. Check the server address, UDP port, and local network access.")
        case .takenOver: String(localized: "Another device took over this session. You can reconnect manually.")
        case .sessionBusy: String(localized: "Another window or device is using this session. Reconnecting shares the terminal and may resize the other display.")
        case .resumeExpired: String(localized: "The session was taken over or the resume credentials expired. Reconnect manually.")
        case .nativeStatusLost: String(localized: "The native status bar disconnected. Reconnect to continue.")
        case .server(let message): message
        }
    }
}

struct ErhuFrame: Sendable {
    static let maxPayload = 16_384

    enum Kind: UInt8, Sendable {
        case attach = 1, ready, input, output, resize, detach, exit, error, listSessions, sessionList
        case attachWithInputMethod = 11, inputMethod, takeover, takeoverResult
        case offer = 17, accept, entry, data, done, operationError, fetch, resource
        case clipboardUpload = 25
        case clipboardFileUpload = 26
        case workspace = 32
        case resume = 33
        case spcAction = 34, metricsSubscription, metricsSample, moveTab, renameTab, closeTab, taskInput
        case attachWithCapabilities = 27, readyWithCapabilities, statusSnapshot, selectTab, statusResult
    }

    let kind: Kind
    var payload = Data()

    var encoded: Data {
        let length = UInt32(payload.count).bigEndian
        var result = Data([kind.rawValue])
        withUnsafeBytes(of: length) { result.append(contentsOf: $0) }
        result.append(payload)
        return result
    }

    static func attach(token: Data, size: TerminalGrid, name: String, inputMethod: Bool = false) -> Self {
        var payload = token
        payload.append(size.encoded)
        payload.append(contentsOf: name.utf8)
        return Self(kind: inputMethod ? .attachWithInputMethod : .attach, payload: payload)
    }

    static func attach(token: Data, size: TerminalGrid, name: String, capabilities: ErhuCapabilities,
                       resumeID: Data? = nil) -> Self {
        var mask = capabilities.rawValue.bigEndian
        var payload = withUnsafeBytes(of: &mask) { Data($0) }
        if let resumeID { payload.append(resumeID) }
        payload.append(attach(token: token, size: size, name: name).payload)
        return Self(kind: resumeID == nil ? .attachWithCapabilities : .resume, payload: payload)
    }

    func readyFields() throws -> (enabled: ErhuCapabilities, resumeID: Data?, name: Data) {
        guard kind == .readyWithCapabilities, payload.count > 4 else { throw ErhuError.invalidFrame }
        let bits = payload.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let enabled = ErhuCapabilities(rawValue: bits)
        let body = payload.dropFirst(4)
        guard enabled.contains(.sessionResume) else { return (enabled, nil, body) }
        guard body.count > 16 else { throw ErhuError.invalidFrame }
        return (enabled, Data(body.prefix(16)), body.dropFirst(16))
    }

    static func takeover(id: UInt32, grid: TerminalGrid) -> Self {
        var encodedID = id.bigEndian
        var payload = withUnsafeBytes(of: &encodedID) { Data($0) }
        payload.append(grid.encoded)
        return Self(kind: .takeover, payload: payload)
    }

    struct Decoder {
        private var buffer = Data()
        var hasRemainder: Bool { !buffer.isEmpty }

        mutating func append(_ bytes: Data) throws -> [ErhuFrame] {
            buffer.append(bytes)
            var frames: [ErhuFrame] = []
            var cursor = buffer.startIndex
            while buffer.endIndex - cursor >= 5 {
                guard let kind = Kind(rawValue: buffer[cursor]) else { throw ErhuError.invalidFrame }
                let length = buffer[(cursor + 1)..<(cursor + 5)].reduce(0) { ($0 << 8) | Int($1) }
                guard length <= ErhuFrame.maxPayload else { throw ErhuError.invalidFrame }
                let end = cursor + 5 + length
                guard end <= buffer.endIndex else { break }
                frames.append(ErhuFrame(kind: kind, payload: Data(buffer[(cursor + 5)..<end])))
                cursor = end
            }
            buffer.removeSubrange(buffer.startIndex..<cursor)
            return frames
        }
    }
}

struct TakeoverResult: Sendable {
    static let peerCloseCode: UInt64 = 0x4552
    let id: UInt32
    let detached: UInt16
    let error: String?

    init(payload: Data) throws {
        guard payload.count >= 7 else { throw ErhuError.invalidFrame }
        id = payload.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let fields = payload.dropFirst(4)
        detached = fields.dropFirst().prefix(2).reduce(UInt16(0)) { ($0 << 8) | UInt16($1) }
        let tail = fields.dropFirst(3)
        switch fields.first {
        case 0 where tail.isEmpty: error = nil
        case 1 where !tail.isEmpty && detached == 0:
            guard let message = String(data: tail, encoding: .utf8) else { throw ErhuError.invalidFrame }
            error = message
        default: throw ErhuError.invalidFrame
        }
    }
}

struct InputMethodEvent: Equatable, Sendable {
    enum Action: UInt8, Sendable { case restore = 0, ascii = 1 }
    let action: Action
    let scope: Data

    init(localScope: UUID) {
        action = .ascii
        scope = Data(localScope.uuidString.replacingOccurrences(of: "-", with: "").utf8)
    }

    init(payload: Data) throws {
        guard payload.count == 33, let first = payload.first, let action = Action(rawValue: first),
              payload.dropFirst().allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else {
            throw ErhuError.invalidFrame
        }
        self.action = action
        scope = Data(payload.dropFirst())
    }
}

struct TerminalGrid: Equatable {
    let columns: UInt16
    let rows: UInt16

    init(columns: Int, rows: Int) {
        self.columns = UInt16(min(max(columns, 1), 1000))
        self.rows = UInt16(min(max(rows, 1), 1000))
    }

    var encoded: Data {
        Data([UInt8(columns >> 8), UInt8(truncatingIfNeeded: columns),
              UInt8(rows >> 8), UInt8(truncatingIfNeeded: rows)])
    }
}

struct SessionList: Decodable {
    let defaultSession: String
    let sessions: [String]

    enum CodingKeys: String, CodingKey {
        case defaultSession = "default"
        case sessions
    }
}
