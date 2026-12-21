#if os(macOS)
import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem
import SwiftUI

enum VoiceModifier: CaseIterable {
    case rightShift, rightCommand, rightOption, leftShift, leftCommand, leftOption

    var title: String {
        switch self {
        case .rightShift: String(localized: "Right Shift ⇧")
        case .rightCommand: String(localized: "Right Command ⌘")
        case .rightOption: String(localized: "Right Option ⌥")
        case .leftShift: String(localized: "Left Shift ⇧")
        case .leftCommand: String(localized: "Left Command ⌘")
        case .leftOption: String(localized: "Left Option ⌥")
        }
    }

    var code: UInt16 {
        switch self {
        case .rightShift: UInt16(kVK_RightShift)
        case .rightCommand: UInt16(kVK_RightCommand)
        case .rightOption: UInt16(kVK_RightOption)
        case .leftShift: UInt16(kVK_Shift)
        case .leftCommand: UInt16(kVK_Command)
        case .leftOption: UInt16(kVK_Option)
        }
    }

    private var flag: NSEvent.ModifierFlags {
        switch self {
        case .leftShift, .rightShift: .shift
        case .leftCommand, .rightCommand: .command
        case .leftOption, .rightOption: .option
        }
    }

    private var sideMask: UInt {
        switch self {
        case .rightShift: UInt(NX_DEVICERSHIFTKEYMASK)
        case .rightCommand: UInt(NX_DEVICERCMDKEYMASK)
        case .rightOption: UInt(NX_DEVICERALTKEYMASK)
        case .leftShift: UInt(NX_DEVICELSHIFTKEYMASK)
        case .leftCommand: UInt(NX_DEVICELCMDKEYMASK)
        case .leftOption: UInt(NX_DEVICELALTKEYMASK)
        }
    }

    // AppKit's shared flag stays down when both sides are held. Prefer the
    // device-specific bits, falling back for keyboards that only report shared flags.
    func isPressed(in flags: NSEvent.ModifierFlags) -> Bool {
        let hasSideInfo = Self.allCases.contains { $0.flag == flag && flags.rawValue & $0.sideMask != 0 }
        return hasSideInfo ? flags.rawValue & sideMask != 0 : flags.contains(flag)
    }
}

struct VoiceShortcut: Codable {
    let code: UInt16
    let modifiers: UInt
    private let recordedLabel: String
    private enum CodingKeys: String, CodingKey {
        case code, modifiers, recordedLabel = "label"
    }

    var modifier: VoiceModifier? {
        modifiers == 0 ? VoiceModifier.allCases.first { $0.code == code } : nil
    }

    var label: String {
        if let modifier { return modifier.title }
        if code == kVK_Space {
            return Self.prefix(.init(rawValue: modifiers)) + String(localized: "Space")
        }
        return recordedLabel
    }

    static let standard = VoiceShortcut(code: UInt16(kVK_ANSI_V), modifiers: [.control, .shift], label: "⌃⇧V")
    static var current: Self {
        guard let data = UserDefaults.standard.data(forKey: "voice.shortcut"),
              let shortcut = try? JSONDecoder().decode(Self.self, from: data) else { return .standard }
        return shortcut
    }

    init(modifier: VoiceModifier) {
        self.init(code: modifier.code, modifiers: [], label: "")
    }

    private static let mask: NSEvent.ModifierFlags = [.control, .option, .command, .shift]
    private init(code: UInt16, modifiers: NSEvent.ModifierFlags, label: String) {
        self.code = code
        self.modifiers = modifiers.rawValue
        self.recordedLabel = label
    }

    private static func prefix(_ flags: NSEvent.ModifierFlags) -> String {
        (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "")
    }

    @MainActor init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.mask)
        guard event.type == .keyDown, !flags.contains(.command), !flags.intersection([.control, .option]).isEmpty,
              let chars = event.characters(byApplyingModifiers: [])?.uppercased(), chars.count == 1,
              "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ".contains(chars),
              !MetalTerminalView.isSPCShortcut(event) else { return nil }
        self.init(code: event.keyCode, modifiers: flags, label: Self.prefix(flags) + chars)
    }

    func matches(_ event: NSEvent) -> Bool {
        guard code == event.keyCode else { return false }
        if let modifier {
            return event.type == .flagsChanged && modifier.isPressed(in: event.modifierFlags)
        }
        return event.type == .keyDown && modifiers == event.modifierFlags.intersection(Self.mask).rawValue
    }

    func released(_ event: NSEvent) -> Bool {
        if let modifier {
            return event.type == .flagsChanged && event.keyCode == code && !modifier.isPressed(in: event.modifierFlags)
        }
        return (event.type == .keyUp && event.keyCode == code) ||
            (event.type == .flagsChanged && event.modifierFlags.rawValue & modifiers != modifiers)
    }
}

extension VoiceInput {
    func handleKey(_ event: NSEvent, shortcut: VoiceShortcut, enabled: Bool, target: VoiceTarget?) -> Bool {
        if let key = heldKey {
            if key.released(event) {
                heldKey = nil
                release()
                return event.type == .keyUp
            }
            if event.type == .keyDown, event.keyCode == kVK_Escape { cancelHold(); return true }
            return event.type == .keyDown && event.keyCode == key.code
        }
        guard enabled, shortcut.matches(event) else { return false }
        if (!busy || canAppend) && (event.type != .keyDown || !event.isARepeat) {
            heldKey = shortcut
            press(target: target)
        }
        return event.type == .keyDown
    }
}

struct VoiceKeyMonitor: NSViewRepresentable {
    var handle: (NSEvent) -> Bool

    final class Monitor: NSView {
        var handle: ((NSEvent) -> Bool)?
        var token: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NSEvent.removeMonitor(token); self.token = nil }
            guard window != nil else { return }
            token = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                guard let self, let window, window.isKeyWindow, window.attachedSheet == nil,
                      event.window === window || event.window == nil else { return event }
                return handle?(event) == true ? nil : event
            }
        }
    }

    func makeNSView(context: Context) -> Monitor { Monitor() }
    func updateNSView(_ view: Monitor, context: Context) { view.handle = handle }
}
#endif
