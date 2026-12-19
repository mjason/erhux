import SwiftUI

struct NativeSPCPanel: View {
    let menu: NativeSPC.Menu
    let highlight: (String) -> Void
    let activate: (NativeSPC.Item) -> Void
    let back: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    private let rowHeight: CGFloat = 31
    private let headerHeight: CGFloat = 34
    private let width: CGFloat = 266
    private let bottom: CGFloat = 32
    #else
    private let rowHeight: CGFloat = 46
    private let headerHeight: CGFloat = 44
    private let width: CGFloat = 320
    private let bottom: CGFloat = 64
    #endif

    var body: some View {
        GeometryReader { proxy in
            let height = max(0, proxy.size.height - 16)
            let gap = min(bottom, max(0, height - headerHeight - 3 * rowHeight - 20))
            let maxList = max(0, height - gap - headerHeight - 17)
            ZStack(alignment: .bottomTrailing) {
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: dismiss)
                    .accessibilityHidden(true)
                VStack(spacing: 0) {
                    header.frame(height: headerHeight)
                    Divider().padding(.horizontal, 8)
                    list.frame(height: min(maxList, rowHeight * CGFloat(menu.rows.count)))
                }
                .padding(8)
                .frame(width: min(width, max(0, proxy.size.width - 24)))
                .glassPanel(in: RoundedRectangle(cornerRadius: 21, style: .continuous))
                .shadow(color: .black.opacity(0.22), radius: 16, y: 6)
                .padding(.trailing, 12).padding(.bottom, gap + 8)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: menu.page)
            }
            .buttonStyle(WorkspaceRowStyle(radius: 12))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, dismiss)
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            if !menu.page.isEmpty {
                Button(action: back) {
                    Image(systemName: "chevron.left").frame(width: headerHeight, height: headerHeight)
                }.accessibilityLabel("Back")
            }
            Text(menu.title).font(.headline).lineLimit(1)
                .padding(.leading, menu.page.isEmpty ? 10 : 0)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Text(verbatim: menu.page.isEmpty ? "SPC" : "SPC " + menu.page.map(String.init).joined(separator: " "))
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                    .frame(width: headerHeight, height: headerHeight)
            }
            .accessibilityLabel("Close")
        }
    }

    private var list: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(menu.rows.enumerated()), id: \.element.id) { index, item in
                        row(item, selected: menu.selection == index)
                            .id(item.id)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: menu.selection, initial: true) { _, index in
                if menu.rows.indices.contains(index) { reader.scrollTo(menu.rows[index].id) }
            }
        }
        .id(menu.page)
        .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .opacity
        ))
        .clipped()
    }

    private func row(_ item: NativeSPC.Item, selected: Bool) -> some View {
        let group = menu.definition.hasChildren(item.id)
        return Button { activate(item) } label: {
            HStack(spacing: 9) {
                Image(systemName: item.icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.destructive ? Color.red : WorkspaceTheme.accent)
                    .frame(width: 21)
                Text(item.title).lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                Text(verbatim: item.key)
                    .font(.callout.monospaced().weight(.medium))
                    .frame(width: 23, height: 21)
                    .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 9).opacity(group ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: rowHeight)
            .background(WorkspaceTheme.accent.opacity(selected ? 0.19 : 0), in: RoundedRectangle(cornerRadius: 12))
        }
        .onHover { inside in if inside { highlight(item.id) } }
        .accessibilityLabel(item.title)
        .accessibilityValue(item.key)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
