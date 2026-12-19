import Foundation
import Observation

struct HostMetrics: Decodable, Sendable {
    struct Core: Decodable, Identifiable, Sendable {
        let id: UInt32
        let utilization: UInt8?

        init(from decoder: Decoder) throws {
            var values = try decoder.unkeyedContainer()
            id = try values.decode(UInt32.self)
            utilization = try values.decodeIfPresent(UInt8.self)
            guard values.isAtEnd else { throw ErhuError.invalidFrame }
        }
    }

    struct Memory: Decodable, Sendable {
        let used: UInt64
        let total: UInt64
        var fraction: Double { total == 0 ? 0 : min(1, Double(used) / Double(total)) }
    }

    struct GPU: Decodable, Sendable {
        let name: String
        let utilization: UInt8?
        let memory: Memory?
        let unifiedMemory: Bool
    }

    let sampled: UInt64
    let cpu: UInt8?
    let cores: [Core]
    let memory: Memory?
    let gpus: [GPU]
    let unifiedMemory: Bool

    static func decode(_ data: Data) -> HostMetrics? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let sample = try? decoder.decode(Self.self, from: data),
              (sample.cpu ?? 0) <= 100,
              Set(sample.cores.map(\.id)).count == sample.cores.count,
              sample.cores.allSatisfy({ ($0.utilization ?? 0) <= 100 }),
              sample.gpus.allSatisfy({ ($0.utilization ?? 0) <= 100 && $0.name.count <= 128 &&
                  !$0.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else { return nil }
        return sample
    }
}

@MainActor @Observable
final class HostMonitor {
    struct Point: Identifiable {
        let id: UInt64
        let cpu: UInt8?
        let gpus: [(name: String, utilization: UInt8?)]
    }

    let subscription: UInt32
    var pinned = false
    var showCores = false
    var scrollSteps = 0
    private(set) var latest: HostMetrics?
    private(set) var history: [Point] = []
    private(set) var waiting = true

    init(subscription: UInt32) {
        self.subscription = subscription
    }

    func receive(_ sample: HostMetrics?, subscription: UInt32) {
        guard subscription == self.subscription else { return }
        waiting = false
        guard let sample else {
            latest = nil
            history.removeAll()
            return
        }
        // Use host time for the chart, including clock changes and duplicate polls.
        if let previous = history.last?.id {
            if previous == sample.sampled { return }
            if previous > sample.sampled { history.removeAll() }
        }
        history.removeAll { sample.sampled - $0.id >= 60 }
        history.append(Point(id: sample.sampled, cpu: sample.cpu, gpus: sample.gpus.map { ($0.name, $0.utilization) }))
        latest = sample
    }
}
