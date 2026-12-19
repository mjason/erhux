import Charts
import SwiftUI

@available(macOS 15, iOS 18, *)
struct HostMonitorPanel: View {
    let monitor: HostMonitor
    let host: String
    let dismiss: () -> Void
    @State private var position = ScrollPosition(edge: .top)
    @State private var scrollY: CGFloat = 0
    @State private var contentHeight: CGFloat = 180
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    private let buttonSize: CGFloat = 30
    private let bottom: CGFloat = 40
    #else
    private let buttonSize: CGFloat = 44
    private let bottom: CGFloat = 72
    #endif
    private let cpuColor = Color(red: 0.43, green: 0.76, blue: 1)
    private let gpuColor = Color(red: 0.39, green: 0.89, blue: 0.73)
    private let memoryColor = Color(red: 0.91, green: 0.73, blue: 0.48)

    var body: some View {
        GeometryReader { proxy in
            let gap = min(bottom, max(0, proxy.size.height - 216))
            let limit = max(0, proxy.size.height - gap - buttonSize - 38)
            ZStack(alignment: .bottomTrailing) {
                if !monitor.pinned {
                    Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss)
                        .accessibilityHidden(true)
                }
                VStack(spacing: 0) {
                    header
                    Divider().padding(.horizontal, 16)
                    ScrollView {
                        readings
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    }
                    .scrollPosition($position)
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, y in scrollY = y }
                    .onChange(of: monitor.scrollSteps) { previous, current in
                        let target = scrollY + CGFloat(current - previous) * 52
                        position.scrollTo(y: max(0, min(target, contentHeight - limit)))
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(contentHeight, limit))
                }
                .frame(width: min(352, max(0, proxy.size.width - 24)))
                .contentShape(Rectangle())
                .glassPanel(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
                .padding(.bottom, gap).padding(.trailing, 12)
                .buttonStyle(WorkspaceRowStyle(radius: 12))
                .accessibilityElement(children: .contain)
                .accessibilityAction(.escape, dismiss)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .task(id: monitor.latest?.sampled) {
            // Silence on an interrupted stream must not leave a frozen "live" reading.
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            monitor.receive(nil, subscription: monitor.subscription)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Resource Monitor").font(.headline)
                Text(verbatim: host).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 2)
            #if os(macOS)
            Button { monitor.pinned.toggle() } label: {
                Image(systemName: monitor.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(monitor.pinned ? WorkspaceTheme.accent : .secondary)
                    .frame(width: buttonSize, height: buttonSize)
            }
            .help(monitor.pinned ? "Unpin Monitor" : "Pin Monitor")
            .accessibilityLabel(monitor.pinned ? "Unpin Monitor" : "Pin Monitor")
            #endif
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: buttonSize, height: buttonSize)
            }
            .accessibilityLabel("Close")
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 9)
    }

    @ViewBuilder private var readings: some View {
        if let sample = monitor.latest {
            VStack(alignment: .leading, spacing: 14) {
                VStack(spacing: 9) {
                    utilization("CPU", symbol: "cpu", value: sample.cpu, color: cpuColor)
                    history(color: cpuColor, value: { $0.cpu })
                    if !sample.cores.isEmpty { coreDetails(sample.cores) }
                }
                if let memory = sample.memory {
                    Divider()
                    memoryBar(memory, title: sample.unifiedMemory ? "Unified Memory" : "Memory", color: memoryColor)
                }
                ForEach(Array(sample.gpus.enumerated()), id: \.offset) { index, gpu in
                    Divider()
                    VStack(alignment: .leading, spacing: 9) {
                        utilization("GPU \(index) · \(gpu.name)", symbol: "display", value: gpu.utilization, color: gpuColor)
                        if gpu.utilization != nil {
                            history(color: gpuColor) { point in
                                guard point.gpus.indices.contains(index), point.gpus[index].name == gpu.name else { return nil }
                                return point.gpus[index].utilization
                            }
                        }
                        if gpu.unifiedMemory {
                            Label("Unified Memory", systemImage: "memorychip").font(.subheadline).foregroundStyle(.secondary)
                        } else if let memory = gpu.memory {
                            memoryBar(memory, title: "GPU Memory", color: gpuColor)
                        }
                    }
                }
            }
            .monospacedDigit()
        } else if monitor.waiting {
            ProgressView("Waiting for metrics…").frame(maxWidth: .infinity, minHeight: 95)
        } else {
            Label("Metrics unavailable", systemImage: "waveform.path.ecg")
                .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 95)
        }
    }

    private func utilization(_ name: String, symbol: String, value: UInt8?, color: Color) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(verbatim: name).font(.headline).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Text(verbatim: value.map { "\($0)%" } ?? "—")
                .font(.title3.weight(.semibold)).foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    private func memoryBar(_ memory: HostMetrics.Memory, title: LocalizedStringKey, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Image(systemName: "memorychip").foregroundStyle(color)
                Text(title).font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Text(verbatim: String(format: "%.1f / %.1f GiB", Double(memory.used) / 1_073_741_824,
                                      Double(memory.total) / 1_073_741_824))
                    .font(.subheadline).lineLimit(1).minimumScaleFactor(0.75)
            }
            ProgressView(value: memory.fraction).tint(color)
        }
        .accessibilityElement(children: .combine)
    }

    private func coreDetails(_ cores: [HostMetrics.Core]) -> some View {
        VStack(spacing: 9) {
            Button {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { monitor.showCores.toggle() }
            } label: {
                HStack {
                    Text("Logical CPUs").font(.subheadline)
                    Spacer()
                    Text(verbatim: "\(cores.count)").font(.subheadline.monospacedDigit())
                    Image(systemName: monitor.showCores ? "chevron.up" : "chevron.down").font(.caption.bold())
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: buttonSize)
            }
            if monitor.showCores {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 8)], spacing: 8) {
                    ForEach(cores) { core in
                        VStack(spacing: 4) {
                            HStack {
                                Text(verbatim: "#\(core.id)").foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(verbatim: core.utilization.map { "\($0)%" } ?? "—")
                            }
                            .font(.caption.monospacedDigit())
                            ProgressView(value: Double(core.utilization ?? 0) / 100).tint(cpuColor)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }

    private func history(color: Color, value: (HostMonitor.Point) -> UInt8?) -> some View {
        let points = monitor.history
        let end = points.last?.id ?? 0
        let values = points.compactMap { point -> Reading? in
            guard let percent = value(point) else { return nil }
            return Reading(id: point.id, seconds: -Int(end - point.id), percent: Int(percent))
        }
        return VStack(spacing: 3) {
            Chart {
                ForEach([0, 50, 100], id: \.self) { level in
                    RuleMark(y: .value("Usage", level))
                        .foregroundStyle(.white.opacity(0.11))
                        .lineStyle(StrokeStyle(lineWidth: 0.7, dash: [3, 3]))
                }
                ForEach(values) { reading in
                    AreaMark(x: .value("Time", reading.seconds), y: .value("Usage", reading.percent))
                        .foregroundStyle(LinearGradient(colors: [color.opacity(0.36), color.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    LineMark(x: .value("Time", reading.seconds), y: .value("Usage", reading.percent))
                        .foregroundStyle(color).lineStyle(StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                }
                if let last = values.last {
                    PointMark(x: .value("Time", last.seconds), y: .value("Usage", last.percent))
                        .symbolSize(22).foregroundStyle(color)
                }
            }
            .chartXScale(domain: -60...0)
            .chartYScale(domain: 0...100)
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .frame(height: 62)
            .padding(.horizontal, 3)
            HStack {
                Text("60s ago")
                Spacer()
                Text("Now")
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private struct Reading: Identifiable {
        let id: UInt64
        let seconds: Int
        let percent: Int
    }
}
