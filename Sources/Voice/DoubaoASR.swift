import Foundation
import zlib

typealias VoiceAudio = AsyncThrowingStream<Data, Error>

protocol SpeechRecognitionProvider: Sendable {
    /// Each update replaces only this hold's transcript. Returning completes the hold.
    func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws
}

enum VoiceError: LocalizedError {
    case invalidResponse, rejected(UInt32), microphone, backlog, timeout, interrupted

    var errorDescription: String? {
        switch self {
        case .invalidResponse: String(localized: "Couldn’t read the transcript. Check your voice service settings.")
        case .rejected(let code): String(localized: "Doubao recognition failed (\(code)). Check your API key and resource plan.")
        case .microphone: String(localized: "Microphone unavailable. Check microphone access and your input device.")
        case .backlog: String(localized: "Recording stopped because the audio upload was too slow.")
        case .timeout: String(localized: "Timed out waiting for the transcript.")
        case .interrupted: String(localized: "Recognition stopped. The transcript so far has been kept.")
        }
    }
}

struct DoubaoASR: SpeechRecognitionProvider {
    let apiKey: String
    let resourceID: String
    var hotwords: [String] = []

    var request: URLRequest {
        var request = URLRequest(url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")!)
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(resourceID, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        return request
    }

    func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
        let session = URLSession(configuration: .ephemeral)
        let socket = session.webSocketTask(with: request)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            socket.resume()
            try await socket.send(.data(try DoubaoFrame.start(hotwords: hotwords)))
            // The service acknowledges the configuration before accepting audio.
            let ack = try await receive(socket)
            guard !ack.last else { throw VoiceError.invalidResponse }
            if let text = ack.text { await update(text) }
            try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask {
                    var packets = DoubaoFrame.Packets()
                    for try await data in audio {
                        for packet in packets.append(data) {
                            try Task.checkCancellation()
                            try await socket.send(.data(packet))
                        }
                    }
                    try Task.checkCancellation()
                    try await socket.send(.data(packets.finish()))
                    return false
                }
                group.addTask {
                    while true {
                        let response = try await receive(socket)
                        if let text = response.text { await update(text) }
                        if response.last { return true }
                    }
                }
                defer {
                    group.cancelAll()
                    socket.cancel(with: .normalClosure, reason: nil)
                }
                while let receivedFinal = try await group.next() {
                    if receivedFinal { break }
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func receive(_ socket: URLSessionWebSocketTask) async throws -> DoubaoFrame.Response {
        guard case .data(let data) = try await socket.receive() else { throw VoiceError.invalidResponse }
        return try DoubaoFrame.decode(data)
    }
}

enum DoubaoFrame {
    static func start(hotwords: [String] = []) throws -> Data {
        var request: [String: Any] = ["model_name": "bigmodel", "result_type": "full",
                                      "enable_nonstream": false, "enable_punc": true,
                                      "enable_itn": true, "show_utterances": true]
        if !hotwords.isEmpty {
            let context = try JSONSerialization.data(withJSONObject: ["hotwords": hotwords.map { ["word": $0] }])
            request["corpus"] = ["context": String(decoding: context, as: UTF8.self)]
        }
        let payload = try JSONSerialization.data(withJSONObject: [
            "user": ["uid": "erhux"],
            "audio": ["format": "pcm", "codec": "raw", "rate": 16000, "bits": 16, "channel": 1],
            "request": request
        ])
        return encode(type: 0x11, sequence: 1, payload: payload)
    }

    // 200 ms of 16 kHz mono PCM16. Reserve the tail for the explicit final packet.
    struct Packets {
        static let size = 6400
        private var pending = Data()
        private var sequence: Int32 = 2

        mutating func append(_ data: Data) -> [Data] {
            pending.append(data)
            var result: [Data] = []
            while pending.count > Self.size {
                result.append(encode(type: 0x21, sequence: sequence, payload: pending.prefix(Self.size)))
                pending.removeFirst(Self.size)
                sequence += 1
            }
            return result
        }

        func finish() throws -> Data {
            guard !pending.isEmpty else { throw VoiceError.microphone }
            return encode(type: 0x23, sequence: -sequence, payload: pending)
        }
    }

    private static func encode(type: UInt8, sequence: Int32, payload: Data) -> Data {
        var frame = Data([0x11, type, type == 0x11 ? 0x10 : 0, 0])
        withUnsafeBytes(of: sequence.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    struct Response {
        let text: String?
        let last: Bool
    }

    static func decode(_ data: Data) throws -> Response {
        let data = Data(data)
        guard data.count >= 8, data[0] >> 4 == 1 else { throw VoiceError.invalidResponse }
        let type = data[1] >> 4, flags = data[1] & 15
        var cursor = Int(data[0] & 15) * 4
        guard cursor >= 4, cursor <= data.count else { throw VoiceError.invalidResponse }
        func word() throws -> UInt32 {
            guard cursor + 4 <= data.count else { throw VoiceError.invalidResponse }
            defer { cursor += 4 }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: UInt32.self).bigEndian }
        }
        if type == 15 { throw VoiceError.rejected(try word()) }
        guard type == 9, flags <= 3 else { throw VoiceError.invalidResponse }
        if flags & 1 != 0 { _ = try word() }
        let count = Int(try word())
        guard count == data.count - cursor else { throw VoiceError.invalidResponse }
        var body = data.suffix(count)
        switch data[2] & 15 {
        case 0: break
        case 1: body = try gunzip(body)
        default: throw VoiceError.invalidResponse
        }
        let last = flags & 2 != 0
        if body.isEmpty { return Response(text: nil, last: last) }
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw VoiceError.invalidResponse
        }
        // Full snapshots replace the previous hypothesis. "definite" ends a sentence,
        // never a hold. A final frame may acknowledge the last nonempty snapshot.
        let result = (json["result"] as? [String: Any]) ?? (json["result"] as? [[String: Any]])?.first ?? json
        let full = result["text"] as? String
        if let full, !full.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Response(text: full, last: last)
        }
        let parts = (result["utterances"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
        let combined = parts?.joined() ?? ""
        return Response(text: combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : combined, last: last)
    }

    private static func gunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 31, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw VoiceError.invalidResponse
        }
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 16384)
            while output.count < 4 * 1024 * 1024 {
                let status = buffer.withUnsafeMutableBufferPointer { bytes in
                    stream.next_out = bytes.baseAddress
                    stream.avail_out = uInt(bytes.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                output.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                if status == Z_STREAM_END { return output }
                guard status == Z_OK else { break }
            }
            throw VoiceError.invalidResponse
        }
    }
}
