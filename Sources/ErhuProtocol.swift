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
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidProfile: "请输入主机名或 IP，以及有效的 UDP 端口。"
        case .invalidToken: "访问令牌需要 64 个十六进制字符。"
        case .invalidCertificate: "无法读取 CA 证书。请选用服务提供的 ca.pem 或 DER 证书。"
        case .keychain(let status): "钥匙串操作失败（\(status)）。"
        case .invalidFrame: "收到了格式无效的 Erhu 帧。"
        case .unexpectedFrame: "收到了与当前连接状态不符的 Erhu 消息。"
        case .disconnected: "远端连接已关闭。"
        case .timeout: "连接超时。请检查服务器地址、UDP 端口和本地网络权限。"
        case .server(let message): message
        }
    }
}

struct ErhuFrame: Sendable {
    static let maxPayload = 16_384

    enum Kind: UInt8, Sendable {
        case attach = 1, ready, input, output, resize, detach, exit, error, listSessions, sessionList
        case offer = 17, accept, entry, data, done, operationError, fetch, resource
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

    static func attach(token: Data, size: TerminalGrid, name: String) -> Self {
        var payload = token
        payload.append(size.encoded)
        payload.append(contentsOf: name.utf8)
        return Self(kind: .attach, payload: payload)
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
