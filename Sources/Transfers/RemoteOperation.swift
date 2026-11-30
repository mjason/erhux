import Foundation
import Network

struct OperationOffer: Decodable, Sendable {
    enum Action: String, Decodable, Sendable { case get, put, preview }
    let action: Action
    let name: Data

    var displayName: String { String(decoding: name, as: UTF8.self) }
}

final class RemoteOperation: Identifiable, Sendable {
    enum Decision: Sendable {
        case download(URL)
        case upload(URL)
        case preview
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
    let updates: AsyncStream<Update>
    private let update: AsyncStream<Update>.Continuation
    private let choices: AsyncStream<Decision>
    private let choice: AsyncStream<Decision>.Continuation
    private let cancellation: AsyncStream<Void>
    private let cancelSignal: AsyncStream<Void>.Continuation

    private init(offer: OperationOffer) {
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
    static func serve(_ stream: ErhuOperationStream, report: (RemoteOperation) -> Void) async {
        do {
            let initial = try await stream.next()
            guard initial.kind == .offer else { throw ErhuError.unexpectedFrame }
            let offer = try JSONDecoder().decode(OperationOffer.self, from: initial.payload)
            try TransferPath.validateName(offer.name)
            let operation = RemoteOperation(offer: offer)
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
                    throw ErhuError.server("操作请求已过期。")
                }
                defer { tasks.cancelAll() }
                return try await tasks.next() ?? .reject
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
        case (.get, .download(let folder)):
            try await FileTransfer.download(offer.name, into: folder, from: stream) { [update] in
                update.yield(.progress($0))
            }
            return "已下载 \(offer.displayName)"
        case (.put, .upload(let url)):
            try await FileTransfer.upload(url, to: stream) { [update] in
                update.yield(.progress($0))
            }
            return "已上传 \(url.lastPathComponent)"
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
