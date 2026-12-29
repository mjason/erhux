import Charts
import SwiftUI

struct TablePreview: View {
    let store: ReviewStore
    @State private var table: DataTable?
    @State private var options = DataTable.Options()
    @State private var display = DataTable.ViewData()
    @State private var comparison = ""
    @State private var error: String?
    @State private var chart = false
    @State private var offset: CGFloat = 0
    @Namespace private var coordinates
    private let first = Color(white: 0.115)
    private struct Query: Equatable {
        let loaded: Bool
        let options: DataTable.Options
        let other: String
    }
    var body: some View {
        VStack(spacing: 0) {
            if let table {
                controls(table)
                if chart { plot }
                Divider()
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        row(table, index: nil)
                        Divider()
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(display.order, id: \.self) { i in row(table, index: i) }
                            }
                        }
                    }
                    .frame(width: CGFloat(table.columns.count) * 138)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.frame(in: .named(coordinates)).minX
                    } action: {
                        offset = min(0, $0)
                    }
                }.coordinateSpace(name: coordinates)
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.orange).padding() }
        }
        .task {
            do {
                let text = store.source
                let tsv = store.ext == "tsv"
                let job = Task.detached(priority: .userInitiated) { try DataTable(text, tsv: tsv) }
                let data = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                guard !Task.isCancelled else { return }
                table = data
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: Query(loaded: table != nil, options: options, other: comparison)) {
            guard let table else { return }
            do {
                let choice = options
                let path = comparison
                error = nil
                if !choice.filter.isEmpty { try await Task.sleep(for: .milliseconds(140)) }
                let other = path.isEmpty ? nil : try await store.remote.fetch("read", path)
                let job = Task.detached(priority: .userInitiated) {
                    try table.view(
                        choice,
                        comparing: other.map {
                            try DataTable(String(decoding: $0, as: UTF8.self), tsv: path.lowercased().hasSuffix(".tsv"))
                        })
                }
                let next = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                if !Task.isCancelled { display = next }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func controls(_ table: DataTable) -> some View {
        HStack(spacing: 10) {
            TextField("Filter rows", text: $options.filter).textFieldStyle(.roundedBorder)
            Text(display.order.count, format: .number).monospacedDigit().foregroundStyle(.secondary)
            if !comparison.isEmpty {
                Text("Δ \(display.differences.count)").font(.caption).foregroundStyle(.orange).fixedSize()
            }
            Button("Chart", systemImage: "chart.xyaxis.line") {
                chart.toggle()
                if chart && options.selected.isEmpty {
                    options.selected = Array(
                        table.columns.indices.filter { c in
                            c > 0
                                && table.rows.prefix(24).contains {
                                    $0.indices.contains(c) && DataTable.number($0[c]) != nil
                                }
                        }.prefix(2))
                }
            }.tint(chart ? WorkspaceTheme.accent : nil)
            Menu {
                Button("Original Order") { options.sort = nil }
                Button("Copy Visible Rows") {
                    let text = [table.columns] + display.order.map { table.rows[$0] }
                    TerminalSession.copyText(text.map { $0.joined(separator: "\t") }.joined(separator: "\n"))
                }
                Divider()
                Text("Compare by First Column")
                Button("No Comparison") { comparison = "" }
                let candidates =
                    store.workspace?.all.flatMap(\.tabs).filter {
                        $0.path != store.file
                            && ["csv", "tsv"].contains(($0.path as NSString).pathExtension.lowercased())
                    } ?? []
                ForEach(candidates, id: \.self) { tab in
                    Button(tab.path, systemImage: tab.path == comparison ? "checkmark" : "tablecells") {
                        comparison = tab.path
                    }
                }
                if candidates.isEmpty { Text("Open a second CSV or TSV to compare.") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Table Options")
        }.labelStyle(.iconOnly).buttonStyle(.borderless).frame(minHeight: 44).padding(.horizontal, 10)
    }

    @ViewBuilder private var plot: some View {
        if display.series.isEmpty {
            Text("Choose numeric columns in the header.").font(.caption).padding()
        } else {
            Chart {
                ForEach(display.series) { series in
                    ForEach(series.points) { point in
                        LineMark(x: .value("Row", point.id), y: .value("Value", point.number))
                            .foregroundStyle(by: .value("Column", series.id))
                    }
                }
            }.chartForegroundStyleScale(range: [Color.mint, .orange])
                .frame(height: 125).padding(.horizontal, 14).padding(.top, 8)
            ForEach(display.series) { s in
                Text(
                    verbatim:
                        "\(s.id)    ↓ \(s.low.formatted())   ↑ \(s.high.formatted())   μ \(s.average.formatted(.number.precision(.fractionLength(0...4))))"
                )
                .lineLimit(1).font(.caption.monospacedDigit()).padding(.bottom, 4)
            }
        }
    }

    private func row(_ table: DataTable, index: Int?) -> some View {
        HStack(spacing: 0) {
            ForEach(table.columns.indices, id: \.self) { c in
                Group {
                    if let i = index {
                        let value = table.value(i, c)
                        Text(verbatim: value).monospacedDigit().font(.callout)
                            .foregroundStyle(display.differences[i]?.contains(c) == true ? Color.orange : .primary)
                            .help(value)
                            .contextMenu {
                                Button("Copy Cell") { TerminalSession.copyText(value) }
                                Button("Copy Row") { TerminalSession.copyText(table.rows[i].joined(separator: "\t")) }
                            }
                    } else {
                        Menu {
                            Button("Sort Ascending") {
                                options.sort = c
                                options.descending = false
                            }
                            Button("Sort Descending") {
                                options.sort = c
                                options.descending = true
                            }
                            Button(options.selected.contains(c) ? "Remove from Chart" : "Add to Chart") {
                                if options.selected.contains(c) {
                                    options.selected.removeAll { $0 == c }
                                } else {
                                    options.selected = Array((options.selected + [c]).suffix(2))
                                }
                                chart = !options.selected.isEmpty
                            }
                        } label: {
                            HStack {
                                Text(verbatim: table.columns[c]).bold()
                                if options.sort == c {
                                    Image(systemName: options.descending ? "arrow.down" : "arrow.up")
                                }
                            }.foregroundStyle(options.selected.contains(c) && chart ? Color.mint : .primary)
                        }.menuStyle(.borderlessButton)
                    }
                }
                .lineLimit(1).padding(.horizontal, 9).frame(
                    width: 138, height: index == nil ? 40 : 31, alignment: .leading
                )
                .background(
                    c == 0 || index == nil ? first : Color(white: (index ?? 0).isMultiple(of: 2) ? 0.085 : 0.066)
                )
                .overlay(alignment: .trailing) { Divider() }
                .offset(x: c == 0 ? -offset : 0).zIndex(c == 0 ? 1 : 0)
            }
        }
    }
}
