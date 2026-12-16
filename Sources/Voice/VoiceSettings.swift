import Security
import Speech
import SwiftUI

enum VoiceProvider: String, CaseIterable {
    case apple, doubao

    var name: String {
        switch self {
        case .apple: "Apple 本机识别"
        case .doubao: "火山引擎 · 豆包实时识别 2.0"
        }
    }

    static var selected: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "voice.provider") ?? "") ?? .apple
    }

    func recognizer() throws -> (any SpeechRecognitionProvider)? {
        switch self {
        case .apple: return AppleASR(language: AppleASR.language)
        case .doubao:
            guard let key = try readKey() else { return nil }
            let concurrent = UserDefaults.standard.bool(forKey: "voice.doubao.concurrent")
            return DoubaoASR(apiKey: key, resourceID: concurrent ? "volc.seedasr.sauc.concurrent" : "volc.seedasr.sauc.duration")
        }
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.erhux.client.voice",
         kSecAttrAccount as String: rawValue]
    }

    func readKey() throws -> String? {
        var search = query
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw ErhuError.keychain(status) }
        return String(data: data, encoding: .utf8)
    }

    func saveKey(_ key: String?) throws {
        if let key {
            let value = [kSecValueData as String: Data(key.utf8)]
            var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
            if status == errSecItemNotFound {
                var item = query.merging(value) { _, new in new }
                item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                status = SecItemAdd(item as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw ErhuError.keychain(status) }
        } else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ErhuError.keychain(status) }
        }
    }
}

struct VoiceSettings: View {
    @Environment(\.dismiss) private var dismiss
    let tryVoice: (() -> Void)?
    @State private var language = AppleASR.language
    @State private var provider = VoiceProvider.selected
    @State private var concurrent = UserDefaults.standard.bool(forKey: "voice.doubao.concurrent")
    @State private var key = ""
    @State private var saved = false
    @State private var remove = false
    @State private var error: String?
    #if os(macOS)
    @State private var shortcut = VoiceShortcut.current
    @State private var listening = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section("识别服务") {
                    Picker("提供商", selection: $provider) {
                        ForEach(VoiceProvider.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    if provider == .apple {
                        AppleVoiceOptions(language: $language)
                    } else {
                        Picker("资源", selection: $concurrent) {
                            Text("小时版").tag(false)
                            Text("并发版").tag(true)
                        }
                        SecureField(saved && !remove ? "已保存 API Key，输入可替换" : "火山引擎语音 API Key", text: $key)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if saved && key.isEmpty {
                            Button(remove ? "撤销删除" : "删除已保存的密钥", role: remove ? nil : .destructive) {
                                remove.toggle()
                            }
                        }
                        Text("按住期间的声音会发送给火山引擎，可能产生费用。密钥仅存于本机钥匙串。")
                            .foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }
                Section("按住说话") {
                    #if os(macOS)
                    LabeledContent("终端快捷键") {
                        Button(listening ? "请按组合键…" : shortcut.label) { listening.toggle() }
                            .background(VoiceKeyMonitor { event in
                                guard listening, event.type == .keyDown else { return false }
                                if event.keyCode == 53 { listening = false }
                                else if let candidate = VoiceShortcut(event) { shortcut = candidate; listening = false }
                                return true
                            })
                        Button("恢复默认") { shortcut = .standard; listening = false }
                    }
                    Text("使用 Control 或 Option 搭配字母、数字或空格，可加 Shift。按 Esc 取消设置。")
                    #else
                    Text("按住终端工具栏的麦克风说话，松开后校对。")
                    #endif
                    if let tryVoice {
                        Button("保存并试用语音输入", systemImage: "waveform") { save(then: tryVoice) }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("语音输入")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { save() } }
            }
            .onChange(of: provider, initial: true) { _, provider in
                key = ""
                remove = false
                error = nil
                guard provider == .doubao else { return }
                do { saved = try provider.readKey() != nil }
                catch { self.error = error.localizedDescription }
            }
        }
        #if os(macOS)
        .frame(width: 500, height: 490)
        #endif
    }

    private func save(then action: (() -> Void)? = nil) {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.utf8.contains(where: { $0 < 33 || $0 > 126 }) else {
            error = "请检查 API Key 是否包含空格或换行。"
            return
        }
        do {
            if provider == .apple {
                UserDefaults.standard.set(language, forKey: "voice.apple.language")
            } else if !value.isEmpty { try provider.saveKey(value) }
            else if remove { try provider.saveKey(nil) }
            let defaults = UserDefaults.standard
            defaults.set(provider.rawValue, forKey: "voice.provider")
            defaults.set(concurrent, forKey: "voice.doubao.concurrent")
            #if os(macOS)
            defaults.set(try JSONEncoder().encode(shortcut), forKey: "voice.shortcut")
            #endif
            action?()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

#if os(macOS)
struct VoiceShortcut: Codable {
    let code: UInt16
    let modifiers: UInt
    let label: String

    static let standard = VoiceShortcut(code: 9, modifiers: NSEvent.ModifierFlags([.control, .shift]).rawValue, label: "⌃⇧V")
    static var current: Self {
        guard let data = UserDefaults.standard.data(forKey: "voice.shortcut"),
              let shortcut = try? JSONDecoder().decode(Self.self, from: data) else { return .standard }
        return shortcut
    }

    private static let mask: NSEvent.ModifierFlags = [.control, .option, .command, .shift]
    private init(code: UInt16, modifiers: UInt, label: String) {
        self.code = code
        self.modifiers = modifiers
        self.label = label
    }

    @MainActor init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(Self.mask)
        guard !flags.contains(.command), !flags.intersection([.control, .option]).isEmpty,
              let chars = event.charactersIgnoringModifiers?.uppercased(), chars.count == 1,
              "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 ".contains(chars),
              !MetalTerminalView.isSPCShortcut(event) else { return nil }
        let prefix = (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "")
        self.init(code: event.keyCode, modifiers: flags.rawValue, label: prefix + (chars == " " ? "空格" : chars))
    }

    func matches(_ event: NSEvent) -> Bool {
        code == event.keyCode && modifiers == event.modifierFlags.intersection(Self.mask).rawValue
    }

    func released(_ event: NSEvent) -> Bool {
        (event.type == .keyUp && event.keyCode == code) ||
        (event.type == .flagsChanged && event.modifierFlags.rawValue & modifiers != modifiers)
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

private struct AppleVoiceOptions: View {
    @Binding var language: String
    @State private var status = ""
    @State private var needsDownload = false
    @State private var downloading = false

    var body: some View {
        Picker("识别语言", selection: $language) {
            Text("跟随系统").tag("")
            Text("普通话").tag("zh-CN")
            Text("粤语").tag("zh-HK")
            Text("English (US)").tag("en-US")
            Text("日本語").tag("ja-JP")
        }
        .disabled(downloading)
        .task(id: language) { await check(download: false) }
        Text("仅在设备上识别，无需 API Key。").foregroundStyle(.secondary)
        if !status.isEmpty { Text(status).font(.footnote) }
        if needsDownload {
            Button(downloading ? "正在下载…" : "下载本机识别语言包") {
                Task { await check(download: true) }
            }
            .disabled(downloading)
        }
    }

    private func check(download: Bool) async {
        let apple = AppleASR(language: language)
        downloading = download
        needsDownload = download
        status = ""
        defer { downloading = false }
        do {
            if #available(macOS 26, iOS 26, *), AppleASR.modern {
                let module = try await apple.module()
                if download, let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                    try await request.downloadAndInstall()
                }
                let state = await AssetInventory.status(forModules: [module])
                try Task.checkCancellation()
                guard state != .unsupported else { throw AppleASR.Failure.unavailable }
                needsDownload = await !AppleASR.isInstalled(module)
                status = needsDownload ? "首次使用此语言需下载 Apple 语言包。" : "本机识别已就绪"
            } else if SFSpeechRecognizer(locale: apple.locale)?.supportsOnDeviceRecognition != true {
                throw AppleASR.Failure.unavailable
            }
        } catch {
            if !Task.isCancelled { status = error.localizedDescription }
        }
    }
}
