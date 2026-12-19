import XCTest
@testable import ErhuX

final class HostMetricsTests: XCTestCase {
    private func sample(_ time: UInt64, cpu: Int = 33) -> HostMetrics? {
        HostMetrics.decode(Data("""
            {"sampled":\(time),"cpu":\(cpu),"cores":[[0,65],[1,null]],"unified_memory":false,
             "memory":{"used":12,"total":48},"gpus":[
               {"name":"GB10","utilization":55,"memory":null,"unified_memory":true},
               {"name":"GPU","utilization":null,"memory":{"used":6,"total":12},"unified_memory":false}
             ]}
            """.utf8))
    }

    func testMetricsWireAndFallback() throws {
        XCTAssertEqual(ErhuCapabilities.nativeMetrics.rawValue, 16)
        XCTAssertEqual(ErhuFrame.metricsSubscription(258).encoded, Data([35,0,0,0,4,0,0,1,2]))
        XCTAssertEqual(ErhuFrame.metricsSubscription(0).payload, Data(repeating: 0, count: 4))
        XCTAssertEqual(ErhuFrame.Kind.metricsSample.rawValue, 36)
        XCTAssertNil(HostMetrics.decode(Data()))
        XCTAssertNil(sample(1, cpu: 101))
        let snapshot = try XCTUnwrap(sample(1))
        XCTAssertEqual(snapshot.cores.map(\.id), [0, 1])
        XCTAssertNil(snapshot.cores[1].utilization)
        XCTAssertEqual(snapshot.memory?.fraction, 0.25)
        XCTAssertEqual(snapshot.gpus.count, 2)
        XCTAssertTrue(snapshot.gpus[0].unifiedMemory)
        XCTAssertNil(snapshot.gpus[0].memory)
        XCTAssertEqual(snapshot.gpus[1].memory?.fraction, 0.5)
        XCTAssertNil(snapshot.gpus[1].utilization)
    }

    @MainActor
    func testWindowUsesHostSecondsAndRejectsOldSubscriptions() async {
        let monitor = HostMonitor(subscription: 2)
        monitor.receive(sample(100), subscription: 1)
        XCTAssertTrue(monitor.waiting)
        for second in 100...170 {
            monitor.receive(sample(UInt64(second)), subscription: 2)
        }
        monitor.receive(sample(170), subscription: 2)
        XCTAssertEqual(monitor.history.count, 60)
        XCTAssertEqual(monitor.history.first?.id, 111)
        XCTAssertEqual(monitor.history.last?.gpus.first?.utilization, 55)
        monitor.receive(sample(215), subscription: 2)
        XCTAssertEqual(monitor.history.map(\.id), Array(UInt64(156)...170) + [215])
        monitor.receive(sample(3), subscription: 2)
        XCTAssertEqual(monitor.history.map(\.id), [3])
        monitor.receive(nil, subscription: 1)
        XCTAssertNotNil(monitor.latest)
        monitor.receive(nil, subscription: 2)
        XCTAssertFalse(monitor.waiting)
        XCTAssertNil(monitor.latest)
        XCTAssertTrue(monitor.history.isEmpty)
    }
}
