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

    func recognizer(hotwords: [String] = []) throws -> (any SpeechRecognitionProvider)? {
        switch self {
        case .apple:
            var service = AppleASR(language: AppleASR.language)
            service.hotwords = hotwords
            return service
        case .doubao:
            guard let data = try VoiceSecret.doubao.read(), let key = String(data: data, encoding: .utf8) else { return nil }
            let concurrent = UserDefaults.standard.bool(forKey: "voice.doubao.concurrent")
            return DoubaoASR(apiKey: key, resourceID: concurrent ? "volc.seedasr.sauc.concurrent" : "volc.seedasr.sauc.duration", hotwords: hotwords)
        }
    }
}

enum VoiceSecret: String {
    case doubao, deepseek

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.erhux.client.voice",
         kSecAttrAccount as String: rawValue]
    }

    static func validate(_ key: String) throws -> String {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.utf8.contains(where: { $0 < 33 || $0 > 126 }) else {
            throw VoiceSettingsError.invalidKey
        }
        return value
    }

    func exists() throws -> Bool {
        // Settings only needs the presence of the item, not its protected data.
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ErhuError.keychain(status) }
        return status == errSecSuccess
    }

    func read() throws -> Data? {
        var search = query
        search[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw ErhuError.keychain(status) }
        return data
    }

    func save(_ key: Data?) throws {
        if let key {
            let value = [kSecValueData as String: key]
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
    @State private var refinement = RefinementPreferences()
    @State private var page = 0
    @State private var words = ""
    @State private var automatic: [VoiceTerm] = []
    @State private var learn = false
    @State private var memory = VoiceMemorySettings()
    @State private var context = false
    @State private var history = false
    private let library = VoiceLibrary.shared
    #if os(macOS)
    @State private var shortcut = VoiceShortcut.current
    @State private var listening = false
    @State private var invalidShortcut = false
    #endif

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Voice Input", selection: $page) {
                    Text("Recording").tag(0)
                    Text("Text Cleanup").tag(1)
                    Text("Dictionary & History").tag(2)
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 16).padding(.top, 12)
                Form {
                    switch page {
                    case 0: recordingSettings
                    case 1: RefinementSection(preferences: $refinement)
                    default:
                        VocabularySettings(words: $words, automatic: $automatic, learn: $learn, context: $context,
                                           history: $history, memory: $memory, library: library)
                    }
                }
                .formStyle(.grouped)
            }
            .onAppear {
                words = library.personal.map(\.line).joined(separator: "\n")
                automatic = library.learned
                memory = VoiceMemorySettings(library.defaults)
                learn = library.defaults.bool(forKey: VoiceLibrary.learnKey)
                context = library.defaults.bool(forKey: VoiceLibrary.contextKey)
                history = library.defaults.bool(forKey: VoiceLibrary.historyKey)
                do { try refinement.load() }
                catch { self.error = error.localizedDescription }
            }
            .alert("Voice Input", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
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
                do { saved = try VoiceSecret.doubao.exists() }
                catch { self.error = error.localizedDescription }
            }
        }
        #if os(macOS)
        .frame(width: 550, height: 600)
        .onDisappear {
            listening = false
            invalidShortcut = false
            shortcut = .current
            refinement = RefinementPreferences()
            provider = .selected
            language = AppleASR.language
            concurrent = UserDefaults.standard.bool(forKey: "voice.doubao.concurrent")
            remove = false
            error = nil
            key = ""
        }
        #endif
    }

    @ViewBuilder private var recordingSettings: some View {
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
                VoiceKeyField(label: "Volcengine Speech API Key", saved: saved, key: $key, remove: $remove)
                Text("Audio is sent to Volcengine during recording. Charges may apply. The API key stays in this device’s Keychain.")
                    .foregroundStyle(.secondary)
            }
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
        do {
            let value = try VoiceSecret.validate(key)
            let terms = VoiceTerm.parse(words)
            let lines = words.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            guard terms.count <= 200, terms.count == lines.count else {
                page = 2
                error = String(localized: "Check duplicate or invalid terms. Use 2–48 letters, digits, spaces or . _ + # - per term.")
                return
            }
            let shortcuts = VoiceSnippet.parse(memory.snippets)
            let count = memory.snippets.split(whereSeparator: \.isNewline).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
            guard shortcuts.count == count, count <= 100 else {
                page = 2
                error = String(localized: "Use up to 100 unique triggers with 2–48 characters and expansions of up to 1,024 characters.")
                return
            }
            let endpoint = try refinement.validatedEndpoint()
            if provider == .apple {
                UserDefaults.standard.set(language, forKey: "voice.apple.language")
            } else if !value.isEmpty { try VoiceSecret.doubao.save(Data(value.utf8)) }
            else if remove { try VoiceSecret.doubao.save(nil) }
            try refinement.save(endpoint: endpoint)
            let defaults = UserDefaults.standard
            library.saveWords(terms, automatic: automatic)
            for entry in library.memories {
                if let confirm = memory.actions[entry.id] { library.manage(entry, confirm: confirm) }
            }
            memory.actions.removeAll()
            defaults.set(memory.snippets, forKey: VoiceLibrary.snippetKey)
            defaults.set(memory.folderOnly, forKey: VoiceLibrary.folderKey)
            library.setLearning(learn, ai: memory.ai)
            defaults.set(context, forKey: VoiceLibrary.contextKey)
            defaults.set(history, forKey: VoiceLibrary.historyKey)
            if !history { library.delete() }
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

private struct VoiceKeyField: View {
    let label: LocalizedStringKey
    let saved: Bool
    @Binding var key: String
    @Binding var remove: Bool

    var body: some View {
        HStack {
            SecureField(label, text: $key, prompt: saved && !remove ? Text("API key saved. Enter a new key to replace it.") : Text(label))
                .labelsHidden()
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            if saved && key.isEmpty {
                Button(role: remove ? nil : .destructive) { remove.toggle() } label: {
                    Label(remove ? "Undo Deletion" : "Delete Saved Key", systemImage: remove ? "arrow.uturn.backward" : "trash")
                        .labelStyle(.iconOnly)
                        #if os(iOS)
                        .frame(minWidth: 32, minHeight: 32)
                        #endif
                }
                .help(remove ? "Undo Deletion" : "Delete Saved Key")
                .buttonBorderShape(.circle)
                .workspaceButtonStyle()
            }
        }
    }
}

private struct RefinementPreferences {
    var mode = DictationMode.current()
    var address = UserDefaults.standard.string(forKey: DeepSeekRefinement.addressKey) ?? DeepSeekRefinement.defaultAddress
    var prompt = UserDefaults.standard.string(forKey: DeepSeekRefinement.promptKey) ?? DeepSeekRefinement.defaultPrompt
    var toolPrompts = UserDefaults.standard.dictionary(forKey: VoiceTransform.promptsKey) as? [String: String] ?? [:]
    var savedEndpoint: URL?
    var key = ""
    var remove = false

    mutating func load() throws {
        self = Self()
        if try VoiceSecret.deepseek.exists() { savedEndpoint = try DeepSeekRefinement.endpoint(address) }
    }

    func validatedEndpoint() throws -> URL {
        let endpoint = try DeepSeekRefinement.endpoint(address)
        let value = try VoiceSecret.validate(key)
        if let savedEndpoint, savedEndpoint != endpoint, value.isEmpty, !remove {
            throw DeepSeekRefinement.Failure.replaceKey
        }
        return endpoint
    }

    mutating func save(endpoint: URL) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty {
            let credential = DeepSeekRefinement.Credential(endpoint: endpoint, key: value)
            try VoiceSecret.deepseek.save(JSONEncoder().encode(credential))
            savedEndpoint = endpoint
        } else if remove {
            try VoiceSecret.deepseek.save(nil)
            savedEndpoint = nil
        }
        address = endpoint.absoluteString
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { prompt = DeepSeekRefinement.defaultPrompt }
        let defaults = UserDefaults.standard
        toolPrompts = toolPrompts.filter { key, value in
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && VoiceTransform(rawValue: key)?.prompt != value
        }
        defaults.set(toolPrompts, forKey: VoiceTransform.promptsKey)
        defaults.set(mode.rawValue, forKey: DictationMode.key)
        defaults.set(address, forKey: DeepSeekRefinement.addressKey)
        defaults.set(prompt == DeepSeekRefinement.defaultPrompt ? nil : prompt, forKey: DeepSeekRefinement.promptKey)
        key = ""
        remove = false
    }
}

private enum VoiceSettingsError: LocalizedError {
    case invalidKey
    var errorDescription: String? { String(localized: "Check the API key for spaces or line breaks.") }
}

private struct RefinementSection: View {
    @Binding var preferences: RefinementPreferences
    @State private var tool = VoiceTransform.prompt

    var body: some View {
        Section("Dictation Cleanup · DeepSeek Flash") {
            Picker("Mode", selection: $preferences.mode) {
                ForEach(DictationMode.allCases, id: \.self) { mode in Text(mode.title).tag(mode) }
            }
            switch preferences.mode {
            case .raw: Text("Keep the recognition result. No cleanup requests are sent.")
            case .cleanup: Text("Fix punctuation and remove filler words without changing the meaning.")
            case .coding: Text("Preserve technical terms and constraints, organize tasks and follow spoken corrections.")
            }
            VoiceKeyField(label: "DeepSeek API Key (optional)", saved: preferences.savedEndpoint != nil,
                          key: $preferences.key, remove: $preferences.remove)
            DisclosureGroup("API Address and Prompt") {
                TextField("API Address", text: $preferences.address, prompt: Text(verbatim: DeepSeekRefinement.defaultAddress))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                if preferences.mode == .coding {
                    HStack {
                        Text("Cleanup Prompt")
                        Spacer()
                        Button("Restore Default") { preferences.prompt = DeepSeekRefinement.defaultPrompt }
                            .disabled(preferences.prompt == DeepSeekRefinement.defaultPrompt)
                            #if os(macOS)
                            .workspaceButtonStyle()
                            #endif
                    }
                    TextEditor(text: $preferences.prompt)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 148)
                        .padding(6)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            DisclosureGroup("Draft Tool Prompts") {
                Picker("Draft Tools", selection: $tool) {
                    ForEach(VoiceTransform.allCases, id: \.self) { action in
                        Text(action.title).tag(action)
                    }
                }
                .pickerStyle(.menu)
                TextEditor(text: Binding(
                    get: { [tool] in preferences.toolPrompts[tool.rawValue] ?? tool.prompt },
                    set: { [tool] value in preferences.toolPrompts[tool.rawValue] = value }
                ))
                    .id(tool)
                    .font(.body)
                    .autocorrectionDisabled()
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 120)
                    .padding(6)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                Button("Restore Default") { preferences.toolPrompts.removeValue(forKey: tool.rawValue) }
                    .disabled(preferences.toolPrompts[tool.rawValue] == nil)
                    #if os(macOS)
                    .workspaceButtonStyle()
                    #endif
            }
            Text("With a key, cleanup sends new transcripts and spelling hints to this API, even with Apple recognition. Voice edits also send the selection or full draft. No audio is sent for cleanup. Charges may apply. Without a key, cleanup is off.")
                .font(.callout).foregroundStyle(.secondary)
        }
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
