import Foundation
import Network

struct OperationOffer: Decodable, Sendable {
    enum Action: String, Decodable, Sendable { case get, put, preview, web }
    let action: Action
    let name: Data

    var displayName: String { String(decoding: name, as: UTF8.self) }
}

final class RemoteOperation: Identifiable, Sendable {
    enum Decision: Sendable {
        case download(URL)
        case upload(URL)
        case preview
        case web(Data)
        case denied(String)
        case reject
    }

    enum Update: Sendable {
        case progress(String)
        case preview(PreviewPage)
        case finished(String?)
        case failed(String)
    }

    let id = UUID()
    let offer: OperationOffer
    let query: WebAgentQuery?
    let updates: AsyncStream<Update>
    private let update: AsyncStream<Update>.Continuation
    private let choices: AsyncStream<Decision>
    private let choice: AsyncStream<Decision>.Continuation
    private let cancellation: AsyncStream<Void>
    private let cancelSignal: AsyncStream<Void>.Continuation

    init(offer: OperationOffer, query: WebAgentQuery? = nil) {
        self.query = query
        self.offer = offer
        (choices, choice) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1))
        (updates, update) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
        (cancellation, cancelSignal) = AsyncStream.makeStream()
    }

    func choose(_ decision: Decision) {
        choice.yield(decision)
        choice.finish()
    }

    func reject() { choose(.reject) }
    func cancel() { cancelSignal.finish() }

    @available(macOS 26, iOS 26, *)
    static func serve(_ initial: ErhuFrame, on stream: ErhuOperationStream, report: (RemoteOperation) -> Void) async {
        do {
            let offer = try JSONDecoder().decode(OperationOffer.self, from: initial.payload)
            try TransferPath.validateName(offer.name)
            var query: WebAgentQuery?
            if offer.action == .web {
                guard WebAgentQuery.commands.contains(offer.displayName) else { throw ErhuError.invalidFrame }
                try await stream.send(.accept)
                var data = Data()
                while true {
                    let frame = try await stream.next()
                    if frame.kind == .done && frame.payload.isEmpty { break }
                    guard frame.kind == .data, !frame.payload.isEmpty, data.count + frame.payload.count <= 65536
                    else { throw ErhuError.invalidFrame }
                    data.append(frame.payload)
                }
                query = try JSONDecoder().decode(WebAgentQuery.self, from: data)
                guard query?.cmd == offer.displayName else { throw ErhuError.invalidFrame }
            }
            let operation = RemoteOperation(offer: offer, query: query)
            report(operation)
            await operation.run(on: stream)
        } catch {
            try? await stream.send(.operationError, Data("Invalid offer".utf8), finish: true)
        }
    }

    @available(macOS 26, iOS 26, *)
    private func run(on stream: ErhuOperationStream) async {
        defer { update.finish() }
        do {
            let decision = try await withThrowingTaskGroup(of: Decision.self) { tasks in
                tasks.addTask { [choices] in
                    var iterator = choices.makeAsyncIterator()
                    return await iterator.next() ?? .reject
                }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(110))
                    throw ErhuError.server(String(localized: "The request expired."))
                }
                defer { tasks.cancelAll() }
                return try await tasks.next() ?? .reject
            }
            if case .denied(let reason) = decision {
                try await stream.send(.operationError, Data(reason.utf8), finish: true)
                return
            }
            if case .reject = decision {
                try await stream.send(.operationError, Data("Declined by user".utf8), finish: true)
                update.yield(.finished(nil))
                return
            }

            let result = try await withThrowingTaskGroup(of: String?.self) { tasks in
                tasks.addTask { [self] in try await process(decision, on: stream) }
                tasks.addTask { [cancellation] in
                    for await _ in cancellation {}
                    throw CancellationError()
                }
                defer { tasks.cancelAll() }
                return try await tasks.next() ?? nil
            }
            update.yield(.finished(result))
        } catch is CancellationError {
            // WebKit and local file handles are closed before the operation is released.
            try? await stream.send(.operationError, Data("Cancelled".utf8), finish: true)
            update.yield(.finished(nil))
        } catch {
            try? await stream.send(.operationError, Data("Client operation failed".utf8), finish: true)
            update.yield(.failed(error.localizedDescription))
        }
    }

    @available(macOS 26, iOS 26, *)
    private func process(_ decision: Decision, on stream: ErhuOperationStream) async throws -> String? {
        switch (offer.action, decision) {
        case (.web, .web(let data)):
            guard data.count <= 16 << 20 else { throw ErhuError.invalidFrame }
            for offset in stride(from: 0, to: data.count, by: ErhuFrame.maxPayload) {
                try await stream.send(.data, data.subdata(in: offset..<min(data.count, offset + ErhuFrame.maxPayload)))
            }
            try await stream.send(.done, finish: true)
            return nil
        case (.get, .download(let folder)):
            try await FileTransfer.download(offer.name, into: folder, from: stream) { [update] in
                update.yield(.progress($0))
            }
            return String(localized: "Downloaded \(offer.displayName)")
        case (.put, .upload(let url)):
            try await FileTransfer.upload(url, to: stream) { [update] in
                update.yield(.progress($0))
            }
            return String(localized: "Uploaded \(url.lastPathComponent)")
        case (.preview, .preview):
            try await PreviewBridge.run(entry: offer.name, stream: stream) { [update] in
                update.yield(.preview($0))
            }
            return nil
        default:
            throw ErhuError.unexpectedFrame
        }
    }
}
