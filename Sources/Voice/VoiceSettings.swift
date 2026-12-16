import Security
import Speech
import SwiftUI

enum VoiceProvider: String, CaseIterable {
    case apple, doubao

    var name: String {
        switch self {
        case .apple: String(localized: "Apple On-Device")
        case .doubao: String(localized: "Volcengine · Doubao ASR 2.0")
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
    #if os(macOS)
    let trial: VoiceInput
    #else
    let tryVoice: (() -> Void)?
    #endif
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
    @State private var invalidShortcut = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section("Speech Recognition") {
                    Picker("Provider", selection: $provider) {
                        ForEach(VoiceProvider.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    if provider == .apple {
                        AppleVoiceOptions(language: $language)
                    } else {
                        Picker("Plan", selection: $concurrent) {
                            Text("Hourly").tag(false)
                            Text("Concurrent").tag(true)
                        }
                        SecureField(saved && !remove ? String(localized: "API key saved. Enter a new key to replace it.") : String(localized: "Volcengine Speech API Key"), text: $key)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        if saved && key.isEmpty {
                            Button(remove ? String(localized: "Undo Deletion") : String(localized: "Delete Saved Key"), role: remove ? nil : .destructive) {
                                remove.toggle()
                            }
                            #if os(macOS)
                            .workspaceButtonStyle()
                            #endif
                        }
                        Text("Audio is sent to Volcengine during recording. Charges may apply. The API key stays in this device’s Keychain.")
                            .foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }
                #if os(macOS)
                Section("Hold to Talk") { shortcutControls }
                #else
                Section("Recording") {
                    Text("Tap the microphone on the terminal toolbar to start recording. Tap it again to stop and review.")
                    if let tryVoice {
                        Button("Save and Try Voice Input", systemImage: "waveform") { save(then: tryVoice) }
                            .foregroundStyle(WorkspaceTheme.accent)
                    }
                }
                #endif
            }
            .formStyle(.grouped)
            .navigationTitle("Voice Input")
            #if os(iOS)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.workspaceButtonStyle(prominent: true)
                }
            }
            #else
            .workspaceActions { settingsActions }
            #endif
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
        .frame(width: 530, height: 466)
        .onDisappear {
            listening = false
            invalidShortcut = false
            shortcut = .current
            provider = .selected
            language = AppleASR.language
            concurrent = UserDefaults.standard.bool(forKey: "voice.doubao.concurrent")
            remove = false
            error = nil
            key = ""
        }
        #endif
    }

    #if os(macOS)
    @ViewBuilder private var settingsActions: some View {
        if trial.phase == .minimized {
            Button("Voice Draft", systemImage: "waveform", action: trial.restore)
                .workspaceButtonStyle()
        } else {
            Button("Save and Try Voice Input", systemImage: "waveform") {
                save { trial.tryVoice() }
            }
            .workspaceButtonStyle()
        }
        Spacer()
        Button("Cancel") { dismiss() }
            .workspaceButtonStyle()
            .keyboardShortcut(.cancelAction)
        Button("Save") { save() }
            .workspaceButtonStyle(prominent: true)
            .keyboardShortcut(.defaultAction)
    }

    @ViewBuilder private var shortcutControls: some View {
        Picker("Terminal Shortcut", selection: Binding(
            get: { shortcut.modifier },
            set: { key in
                shortcut = key.map(VoiceShortcut.init(modifier:)) ?? .standard
                listening = false
                invalidShortcut = false
            }
        )) {
            Text("Key Combination").tag(nil as VoiceModifier?)
            Divider()
            ForEach(VoiceModifier.allCases, id: \.self) { key in
                Text(key.title).tag(Optional(key))
            }
        }
        if shortcut.modifier == nil {
            LabeledContent("Change Shortcut") {
                Button(listening ? String(localized: "Press a Shortcut…") : shortcut.label) {
                    listening.toggle()
                    invalidShortcut = false
                }
                .workspaceButtonStyle()
                .buttonBorderShape(.capsule)
                .background(VoiceKeyMonitor { event in
                    guard listening, event.type == .keyDown else { return false }
                    if event.keyCode == 53 { listening = false }
                    else if let candidate = VoiceShortcut(event) { shortcut = candidate; listening = false }
                    invalidShortcut = listening
                    return true
                })
                Button("Restore Default", systemImage: "arrow.counterclockwise") {
                    shortcut = .standard
                    listening = false
                    invalidShortcut = false
                }
                .labelStyle(.iconOnly)
                .help("Restore Default")
                .workspaceButtonStyle()
                .buttonBorderShape(.circle)
                .disabled(!listening && shortcut.label == VoiceShortcut.standard.label)
            }
            if invalidShortcut {
                Text("That shortcut is unavailable. Try another combination.").foregroundStyle(.orange)
            }
            Text("Click the shortcut, then press Control or Option with a letter, number, or Space. You can add Shift. Press Esc to cancel.")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            Text("Recording starts immediately when you press this key, even in other shortcuts. Release to review.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
    #endif

    private func save(then action: (() -> Void)? = nil) {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.utf8.contains(where: { $0 < 33 || $0 > 126 }) else {
            error = String(localized: "Check the API key for spaces or line breaks.")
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
            if provider == .doubao {
                saved = !value.isEmpty || (saved && !remove)
                key = ""
                remove = false
            }
            listening = false
            invalidShortcut = false
            error = nil
            #endif
            action?()
            #if os(macOS)
            if action == nil { dismiss() }
            #else
            dismiss()
            #endif
        } catch { self.error = error.localizedDescription }
    }
}


private struct AppleVoiceOptions: View {
    @Binding var language: String
    @State private var status = ""
    @State private var needsDownload = false
    @State private var downloading = false

    var body: some View {
        Picker("Recognition Language", selection: $language) {
            Text("System Default").tag("")
            Text("Mandarin").tag("zh-CN")
            Text("Cantonese").tag("zh-HK")
            Text("English (US)").tag("en-US")
            Text("Japanese").tag("ja-JP")
        }
        .disabled(downloading)
        .task(id: language) { await check(download: false) }
        Text("Speech is processed on this device. No API key required.").foregroundStyle(.secondary)
        if !status.isEmpty { Text(status).font(.footnote) }
        if needsDownload {
            Button(downloading ? String(localized: "Downloading…") : String(localized: "Download Language Pack")) {
                Task { await check(download: true) }
            }
            .disabled(downloading)
            #if os(macOS)
            .workspaceButtonStyle()
            #endif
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
                status = needsDownload ? String(localized: "Download the Apple language pack before using this language.") : String(localized: "On-device recognition is ready.")
            } else if SFSpeechRecognizer(locale: apple.locale)?.supportsOnDeviceRecognition != true {
                throw AppleASR.Failure.unavailable
            }
        } catch {
            if !Task.isCancelled { status = error.localizedDescription }
        }
    }
}

#if os(macOS)
struct MacVoiceSettings: View {
    @State private var trial = VoiceInput()

    var body: some View {
        VoiceSettings(trial: trial)
            .disabled(trial.panelVisible)
            .overlay {
                if trial.panelVisible {
                    VoiceLayer(voice: trial, session: nil)
                        .background(VoiceKeyMonitor { event in
                            trial.handleKey(event, shortcut: .current, enabled: true, target: nil)
                        })
                }
            }
            .alert("Voice Input", isPresented: Binding(
                get: { trial.alert != nil },
                set: { if !$0 { trial.alert = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: { Text(trial.alert ?? "") }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                trial.interrupt()
            }
            .onDisappear { trial.discard() }
    }
}
#endif
