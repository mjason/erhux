import CoreText
import OSLog
import SwiftTerm
import SwiftUI
import os

#if os(macOS)
import AppKit
private typealias NativeFont = NSFont
private typealias NativeColor = NSColor
#else
import UIKit
private typealias NativeFont = UIFont
private typealias NativeColor = UIColor
#endif

enum WorkspaceTheme {
    private static let fontSize: CGFloat = 18
    private static let terminalBackground = NativeColor(red: 16.0 / 255, green: 17.0 / 255, blue: 20.0 / 255, alpha: 1)
    #if os(macOS)
    static let terminal = SwiftUI.Color(nsColor: terminalBackground)
    #else
    static let terminal = SwiftUI.Color(uiColor: terminalBackground)
    #endif
    static let text = SwiftUI.Color(hex: 0xf0f1f3)
    static let secondary = SwiftUI.Color(hex: 0xa9b0bc)
    static let accent = SwiftUI.Color(hex: 0x9dc3e7)
    static let online = SwiftUI.Color(hex: 0xb5bd68)

    private static let colors: [UInt32] = [
        0x1d1f21, 0xcc6666, 0xb5bd68, 0xf0c674, 0x81a2be, 0xb294bb, 0x8abeb7, 0xc5c8c6,
        0x666666, 0xd54e53, 0xb9ca4a, 0xe7c547, 0x7aa6da, 0xc397d8, 0x70c0b1, 0xeaeaea
    ]

    @ViewBuilder
    static var windowBackground: some View {
        #if os(macOS)
        if #available(macOS 26, *) {
            Color.clear
                .glassEffect(.regular, in: Rectangle())
                .overlay(terminal.opacity(0.82))
        } else {
            terminal
        }
        #else
        terminal
        #endif
    }

    @MainActor
    static func configure(_ view: TerminalView) {
        view.font = terminalFont
        view.glyphFallbackProvider = nerdFont
        view.nativeBackgroundColor = terminalBackground
        #if os(macOS)
        if #available(macOS 26, *) {
            // The window supplies the background for default terminal cells.
            view.backgroundOpacity = 0
        }
        #endif
        view.nativeForegroundColor = NativeColor.white
        view.caretColor = NativeColor.white
        view.installColors(colors.map {
            SwiftTerm.Color(red8: UInt16(($0 >> 16) & 255), green8: UInt16(($0 >> 8) & 255), blue8: UInt16($0 & 255))
        })
        #if os(iOS)
        view.inputAccessoryView = nil
        #endif
    }

    @MainActor
    private static let terminalFont: NativeFont = {
        let base = NativeFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        guard let chinese = NativeFont(name: "PingFangSC-Regular", size: fontSize) else { return base }
        let cascade = [CTFontCopyFontDescriptor(chinese as CTFont)]
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: cascade] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base as CTFont, fontSize, nil, descriptor) as NativeFont
    }()

    private static let nerdFont: NerdGlyphs? = {
        guard let url = Bundle.main.url(forResource: "SymbolsNerdFontMono-Regular", withExtension: "ttf"),
              let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
              let descriptor = descriptors.first else { return nil }
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        return NerdGlyphs(descriptor: descriptor)
    }()

}

/// SwiftTerm consults this on either render path, including its Metal render thread.
private final class NerdGlyphs: TerminalGlyphFallbackProvider, @unchecked Sendable {
    let generation: UInt64 = 0
    private let descriptor: CTFontDescriptor
    private let coverage: CharacterSet
    private let fonts = OSAllocatedUnfairLock(initialState: [CGFloat: CTFont]())

    init(descriptor: CTFontDescriptor) {
        self.descriptor = descriptor
        coverage = CTFontCopyCharacterSet(CTFontCreateWithFontDescriptor(descriptor, 18, nil)) as CharacterSet
    }

    func placementPolicy(for scalar: Unicode.Scalar) -> TerminalGlyphPlacementPolicy? {
        guard scalar.properties.generalCategory == .privateUse, coverage.contains(scalar) else { return nil }
        let placement: TerminalGlyphPlacementPolicy.Placement =
            (0xe0b0...0xe0b3).contains(scalar.value) ? .stretch : .icon
        return TerminalGlyphPlacementPolicy(placement: placement)
    }

    func fallbackFont(forPointSize size: CGFloat) -> CTFont? {
        fonts.withLock { cache in
            if let font = cache[size] { return font }
            let font = CTFontCreateWithFontDescriptor(descriptor, size, nil)
            cache[size] = font
            return font
        }
    }
}

private extension SwiftUI.Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

@MainActor
final class MetalTerminalView: TerminalView {
    var onRenderer: ((String) -> Void)?
    private var attemptedMetal = false

    #if os(macOS)
    private lazy var spcInputSource = SPCInputSource(terminal: self)

    func handleSPCInputSource(_ event: InputMethodEvent) { spcInputSource.handle(event) }
    func resetSPCInputSource() { spcInputSource.reset() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            window.tabbingMode = .disallowed
            if #available(macOS 26, *) {
                window.isOpaque = false
                window.backgroundColor = .clear
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
            }
            activateMetal()
            window.makeFirstResponder(self)
        } else {
            resetSPCInputSource()
        }
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { activateMetal() }
    }
    #endif

    private func activateMetal() {
        guard !attemptedMetal else { return }
        attemptedMetal = true
        do {
            try setUseMetal(true)
            onRenderer?(isUsingMetalRenderer ? "Metal" : "CoreGraphics")
            Logger(subsystem: "dev.erhux.client", category: "Rendering").notice(
                "SwiftTerm renderer: \(self.isUsingMetalRenderer ? "Metal" : "CoreGraphics", privacy: .public)"
            )
        } catch {
            onRenderer?("CoreGraphics")
            Logger(subsystem: "dev.erhux.client", category: "Rendering").error(
                "Metal initialization failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}

#if os(macOS)
struct TerminalSurface: NSViewRepresentable {
    let terminal: MetalTerminalView

    func makeNSView(context: Context) -> MetalTerminalView { terminal }
    func updateNSView(_ view: MetalTerminalView, context: Context) {}
}
#else
struct TerminalSurface: UIViewRepresentable {
    let terminal: MetalTerminalView

    func makeUIView(context: Context) -> MetalTerminalView { terminal }
    func updateUIView(_ view: MetalTerminalView, context: Context) {}
}
#endif
