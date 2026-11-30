import Foundation
import Network

@available(macOS 26, iOS 26, *)
actor ErhuOperationStream {
    private let stream: QUIC.Stream<QUICStream>
    private var decoder = ErhuFrame.Decoder()
    private var pending: ArraySlice<ErhuFrame> = []
    private var eof = false

    init(_ stream: QUIC.Stream<QUICStream>) { self.stream = stream }

    func next() async throws -> ErhuFrame {
        while pending.isEmpty {
            guard !eof else { throw decoder.hasRemainder ? ErhuError.invalidFrame : ErhuError.disconnected }
            let message = try await stream.receive(atMost: 32_768)
            pending = try decoder.append(message.content)[...]
            eof = message.metadata.endOfStream || message.content.isEmpty
        }
        let frame = pending.removeFirst()
        if frame.kind == .operationError {
            throw ErhuError.server(String(decoding: frame.payload, as: UTF8.self))
        }
        return frame
    }

    func send(_ kind: ErhuFrame.Kind, _ payload: Data = Data(), finish: Bool = false) async throws {
        guard payload.count <= ErhuFrame.maxPayload else { throw ErhuError.invalidFrame }
        try await stream.send(ErhuFrame(kind: kind, payload: payload).encoded, endOfStream: finish)
    }

    func finish() async throws {
        try await stream.send(Data(), endOfStream: true)
    }

    func sendJSON(_ kind: ErhuFrame.Kind, _ value: some Encodable) async throws {
        try await send(kind, JSONEncoder().encode(value))
    }
}
