import CoreText
import SwiftTerm
import SwiftUI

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
    static func terminalIconFont(size: CGFloat) -> CTFont {
        CTFontCreateWithName(terminalFontName as CFString, size, nil)
    }

    @MainActor
    static let captionCapHeight: CGFloat = {
        #if os(macOS)
        return NativeFont.preferredFont(forTextStyle: .caption1).capHeight
        #else
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        return NativeFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).capHeight
        #endif
    }()

    @MainActor
    private static let terminalFontName: String = {
        // SwiftTerm derives ANSI bold and italic faces from the primary font's family.
        for face in ["Regular", "Bold", "Italic", "BoldItalic"] {
            if let url = Bundle.main.url(forResource: "ErhuXTerminal-\(face)", withExtension: "ttf") {
                CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            }
        }
        return "ErhuXTerminal-Regular"
    }()

    @MainActor
    private static let terminalFont: NativeFont = {
        let base = NativeFont(name: terminalFontName, size: fontSize)
            ?? NativeFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        guard let chinese = NativeFont(name: "PingFangSC-Regular", size: fontSize) else { return base }
        let cascade = [CTFontCopyFontDescriptor(chinese as CTFont)]
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontCascadeListAttribute: cascade] as CFDictionary)
        return CTFontCreateCopyWithAttributes(base as CTFont, fontSize, nil, descriptor) as NativeFont
    }()

}

private extension SwiftUI.Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255,
                  blue: Double(hex & 255) / 255)
    }
}

extension View {
    @ViewBuilder
    func glassPanel(in shape: some Shape) -> some View {
        if #available(macOS 26, iOS 26, *) {
            glassEffect(.regular, in: shape)
        } else {
            background(.regularMaterial, in: shape)
        }
    }

    #if os(macOS)
    func workspaceActions<Actions: View>(@ViewBuilder _ actions: () -> Actions) -> some View {
        VStack(spacing: 0) {
            self
            HStack(spacing: 10, content: actions)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
        }
    }
    #endif

    @ViewBuilder
    func workspaceButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26, iOS 26, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else if prominent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
    }
}

// Rows and keys share a surface. Keep feedback inside the existing hit area.
struct WorkspaceRowStyle: ButtonStyle {
    var radius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(.white.opacity(configuration.isPressed ? 0.13 : 0))
            }
            .contentShape(Rectangle())
            #if os(iOS)
            .hoverEffect(.highlight)
            #endif
    }
}
