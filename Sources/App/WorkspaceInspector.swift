import SwiftUI

struct WorkspaceInspector: View {
    let project: WorkspaceProject
    let desk: WorkspaceDesk

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let stacked = project.stacked
            let enough = stacked ? size.height >= 450 : size.width >= 680
            let paired = project.groups.count > 1 && enough
            let span = stacked ? size.height : size.width
            let minimum: CGFloat = stacked ? 220 : 336
            let first = min(span - minimum, max(minimum, span * project.split))
            ZStack(alignment: .topLeading) {
                ForEach(project.groups, id: \.groupID) { group in
                    let primary = group === project.groups.first
                    let showing = paired || group === project.active
                    let extent = primary ? first : span - first
                    ReviewView(store: group, desk: desk)
                        .frame(width: paired && !stacked ? extent : size.width,
                               height: paired && stacked ? extent : size.height)
                        .clipped()
                        .opacity(showing ? 1 : 0)
                        .allowsHitTesting(showing)
                        .accessibilityHidden(!showing)
                        .simultaneousGesture(TapGesture().onEnded { desk.focus(group) })
                        .modifier(DocumentDropZone(group: group))
                        .disabled(!showing)
                        .offset(x: paired && !primary && !stacked ? first : 0,
                                y: paired && !primary && stacked ? first : 0)
                }
                if paired {
                    WorkspaceDivider(vertical: !stacked, reset: { project.split = 0.5 }) { delta in
                        project.split = min(span - minimum, max(minimum, first + delta)) / span
                    }.offset(x: stacked ? 0 : first - 0.5, y: stacked ? first - 0.5 : 0)
                }
            }
            .onChange(of: paired, initial: true) { _, value in project.paired = value }
            .onChange(of: size, initial: true) { _, size in
                project.canStack = size.height >= 450
                project.canTile = size.width >= 680
            }
        }
        .background(Color(white: 0.075))
    }
}

struct DocumentDropZone: ViewModifier {
    let group: ReviewStore
    @State private var edge: WorkspaceProject.Drop?
    @State private var size: CGSize = .zero

    func body(content: Content) -> some View {
        content.overlay(alignment: edge == .bottom ? .bottom : .trailing) {
            if let edge {
                RoundedRectangle(cornerRadius: 8).fill(WorkspaceTheme.accent.opacity(0.18))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceTheme.accent))
                    .frame(width: edge == .right ? size.width / 2 : nil,
                           height: edge == .bottom ? size.height / 2 : nil)
                    .padding(5).allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        #if os(macOS)
        .overlay {
            let zone = Zone(group: group, size: size, edge: $edge)
            LocalTabTarget(type: TabMovement.document, tab: false) { point in
                let next = point.flatMap(zone.placement)
                if next != edge { edge = next }
            } commit: { _ = zone.commit($0) }
        }
        #else
        .onDrop(of: [TabMovement.document], delegate: Zone(group: group, size: size, edge: $edge))
        #endif
    }

    private struct Zone: DropDelegate {
        let group: ReviewStore
        let size: CGSize
        @Binding var edge: WorkspaceProject.Drop?

        func placement(_ point: CGPoint) -> WorkspaceProject.Drop? {
            guard let project = group.workspace, let drag = TabMovement.documentDrag,
                  let source = project.all.first(where: { $0.groupID == drag.group }) else { return nil }
            if project.groups.count == 1 && project.groups.first === group &&
                (source !== group || source.tabs.count > 1) {
                if project.canStack && point.y > size.height * 0.73 { return .bottom }
                if project.canTile && point.x > size.width * 0.73 { return .right }
            }
            return source === group ? nil : .center
        }

        func dropUpdated(info: DropInfo) -> DropProposal? {
            let next = placement(info.location)
            if next != edge { edge = next }
            return DropProposal(operation: next == nil ? .cancel : .move)
        }

        func dropExited(info: DropInfo) { edge = nil }
        func performDrop(info: DropInfo) -> Bool {
            commit(info.location)
        }
        func commit(_ point: CGPoint) -> Bool {
            defer { edge = nil; TabMovement.documentDrag = nil }
            guard let target = placement(point), let project = group.workspace,
                  let drag = TabMovement.documentDrag,
                  let source = project.all.first(where: { $0.groupID == drag.group }) else { return false }
            return project.move(drag.tab, from: source, to: group, edge: target)
        }
    }
}

struct WorkspacePorts: View {
    let project: WorkspaceProject
    @State private var port = ""
    @State private var loading = false

    private func refresh() async {
        let remote = project.active.remote
        loading = true
        defer { loading = false }
        do {
            let rows = try await remote.fetchPorts()
            guard !Task.isCancelled, remote.client == project.active.remote.client else { return }
            project.ports = rows.sorted { $0.inWorkspace == $1.inWorkspace ? $0.port < $1.port : $0.inWorkspace }
            project.portalError = nil
        } catch {
            if !Task.isCancelled { project.portalError = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                TextField("Port", text: $port)
                    .workbenchField()
                    .onSubmit { open() }
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                Button("Open", systemImage: "arrow.right.circle", action: open)
                    .disabled(UInt16(port) ?? 0 == 0).help("Open")
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }.disabled(loading).help("Refresh")
            }
            .labelStyle(.iconOnly).buttonStyle(WorkbenchIconStyle()).padding(.horizontal, 12)
            ScrollView {
                LazyVStack(spacing: 3) {
                    if let error = project.portalError { Text(error).font(.caption).foregroundStyle(.orange).padding() }
                    if !loading && project.ports.isEmpty { Text("No listening ports").foregroundStyle(.secondary).padding() }
                    ForEach(project.ports) { item in
                        Button {
                            project.openPort(item.port)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.allowed ? "globe" : "lock")
                                    .foregroundStyle(item.inWorkspace ? WorkspaceTheme.accent : WorkspaceTheme.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: "localhost:\(item.port)").monospacedDigit().lineLimit(1)
                                    if let process = item.process { Text(process).font(.caption).foregroundStyle(.secondary) }
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: 44).padding(.horizontal, 9)
                            .background(project.active.port == item.port ? Color.blue.opacity(0.28) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }.buttonStyle(WorkspaceRowStyle()).disabled(!item.allowed)
                    }
                }.padding(.horizontal, 7)
            }
        }
        .task(id: project.active.remote.client) {
            repeat {
                await refresh()
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            } while !Task.isCancelled
        }
    }
    private func open() {
        if let value = UInt16(port), value > 0 { project.openPort(value) }
    }
}
