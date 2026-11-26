import Foundation
import Security

struct ServerProfile: Codable, Equatable {
    var host = "192.168.2.70"
    var port: UInt16 = 28473
    var certificateChain: [Data] = []
    var spcInputMethod: Bool?

    var usesSPCInputMethod: Bool { spcInputMethod ?? true }

    private static let keychainService = "dev.erhux.client.access-token"

    private var tokenQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: "\(host):\(port)"
        ]
    }

    var endpoint: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    func token() throws -> Data? {
        var query = tokenQuery
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw ErhuError.keychain(status) }
        guard let data = item as? Data, data.count == 32 else { throw ErhuError.invalidToken }
        return data
    }

    func saveToken(_ token: Data) throws {
        let data = [kSecValueData as String: token]
        var status = SecItemUpdate(tokenQuery as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            var item = tokenQuery.merging(data) { _, new in new }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ErhuError.keychain(status) }
    }

    static func decodeToken(_ text: String) throws -> Data {
        let hex = Array(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        guard hex.count == 64 else { throw ErhuError.invalidToken }
        var token = Data()
        for index in stride(from: 0, to: hex.count, by: 2) {
            guard let byte = UInt8(String(decoding: hex[index..<index + 2], as: UTF8.self), radix: 16),
                  hex[index] != 43, hex[index] != 45 else { throw ErhuError.invalidToken }
            token.append(byte)
        }
        return token
    }

    static func readCertificates(_ data: Data) throws -> [Data] {
        if SecCertificateCreateWithData(nil, data as CFData) != nil { return [data] }
        let begin = "-----BEGIN CERTIFICATE-----"
        let end = "-----END CERTIFICATE-----"
        let text = String(decoding: data, as: UTF8.self)
        let bodies = text.components(separatedBy: begin).dropFirst()
        guard !bodies.isEmpty else { throw ErhuError.invalidCertificate }
        return try bodies.map { body in
            guard let closing = body.range(of: end),
                  let der = Data(base64Encoded: String(body[..<closing.lowerBound]), options: .ignoreUnknownCharacters),
                  SecCertificateCreateWithData(nil, der as CFData) != nil else {
                throw ErhuError.invalidCertificate
            }
            return der
        }
    }
}
