import Foundation
import Observation

enum DictationMode: String, CaseIterable {
    case raw, cleanup, coding
    var title: String {
        switch self {
        case .raw: String(localized: "Raw Transcript")
        case .cleanup: String(localized: "Smart Cleanup")
        case .coding: String(localized: "Coding Assistant")
        }
    }
    static let key = "voice.cleanup.mode"
    static func current(_ defaults: UserDefaults = .standard) -> Self {
        Self(rawValue: defaults.string(forKey: key) ?? "") ?? .coding
    }

    // Do not bypass a user-authored instruction, even on a single word.
    static func isSimple(_ text: String) -> Bool {
        ["好", "好的", "可以", "继续", "谢谢", "确定", "取消", "OK", "Yes", "No"].contains(text)
    }
}

struct VoiceTerm: Codable, Hashable, Identifiable, Sendable {
    let heard: String
    let word: String
    var id: String { heard.lowercased() }
    var line: String { heard == word ? word : "\(heard) => \(word)" }

    static let builtins = parse("""
    二胡 X => ErhuX
    克劳德 code => Claude Code
    可得克斯 => Codex
    Swift UI => SwiftUI
    Git
    git diff
    GitLab
    pytest
    SwiftTerm
    TextKit
    AppKit
    UIKit
    Swift
    Test Flight => TestFlight
    GitHub
    DeepSeek
    ChatGPT
    TypeScript
    JavaScript
    Node.js
    Python
    Ruby
    Rust
    CUDA
    Tree-sitter
    Docker
    Kubernetes
    PostgreSQL
    Redis
    WebSocket
    QUIC
    JSON
    YAML
    Markdown
    Xcode
    macOS
    iPadOS
    """)

    static func valid(_ value: String) -> Bool {
        guard (2...48).contains(value.count), value.contains(where: \.isLetter),
              !value.lowercased().hasPrefix("sk-"),
              !value.contains("-----"), !value.contains("..") else { return false }
        return value.allSatisfy { $0.isLetter || $0.isNumber || " ._+#-".contains($0) }
    }

    static func parse(_ input: String) -> [Self] {
        var seen = Set<String>()
        return input.split(whereSeparator: \.isNewline).compactMap { line in
            let pair = line.components(separatedBy: "=>").map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count <= 2, let heard = pair.first, let word = pair.last,
                  valid(heard), valid(word), seen.insert(heard.lowercased()).inserted else { return nil }
            return Self(heard: heard, word: word)
        }
    }

    // Learn a single spelling change only. Ignore insertions, deletions, sentences and paste blocks.
    static func correction(from old: String, to new: String) -> Self? {
        guard old != new, old.utf8.count < 16384, new.utf8.count < 16384 else { return nil }
        let before = Array(old), after = Array(new)
        var start = 0, a = before.count, b = after.count
        while start < min(a, b), before[start] == after[start] { start += 1 }
        while start < min(a, b), before[a - 1] == after[b - 1] { a -= 1; b -= 1 }
        func identifier(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
        while start > 0 && identifier(before[start - 1]) { start -= 1 }
        while a < before.count && identifier(before[a]) { a += 1; b += 1 }
        let heard = String(before[start..<a]), word = String(after[start..<b])
        guard valid(heard), valid(word), !word.contains(" "), word.count <= 32,
              word.contains(where: { $0.isASCII && $0.isLetter }), heard.count <= 32,
              !word.allSatisfy({ $0.isHexDigit }) else { return nil }
        if heard.allSatisfy(\.isASCII) && word.allSatisfy(\.isASCII) {
            let oldKey = heard.lowercased().filter { $0.isLetter || $0.isNumber }
            let newKey = word.lowercased().filter { $0.isLetter || $0.isNumber }
            guard VoiceVocabulary.close(oldKey, newKey, newKey.count >= 7 ? 2 : 1) else { return nil }
        }
        return Self(heard: heard, word: word)
    }
}

struct VoiceVocabulary: Sendable {
    let terms: [VoiceTerm]
    private let tentative: [VoiceTerm]
    private let corrections: [VoiceTerm]

    init(personal: [VoiceTerm] = [], project: [String] = [], coding: Bool = true, tentative: [VoiceTerm] = []) {
        corrections = personal.filter { $0.heard != $0.word }
        var seen = Set<String>()
        let local = coding ? project.filter(VoiceTerm.valid).prefix(100).map { VoiceTerm(heard: $0, word: $0) } : []
        terms = (personal + local + (coding ? VoiceTerm.builtins : [])).filter { seen.insert($0.id).inserted }
        self.tentative = tentative.filter { seen.insert($0.id).inserted }
    }

    func spelling(for text: String, mode: DictationMode) -> VoiceSpelling {
        VoiceSpelling(text, rules: mode == .raw ? [] : corrections)
    }

    var hotwords: [String] {
        var seen = Set<String>()
        return Array(terms.map(\.word).filter { $0.count <= 20 && seen.insert($0.lowercased()).inserted }.prefix(80))
    }

    func hints(for transcript: String) -> [String] {
        func compact(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let sample = String(transcript.prefix(12000))
        let normalized = compact(sample)
        var matches = [String]()
        var possible = [String]()
        // Join up to three spoken parts of a camelCase identifier. Compare only similar lengths.
        let parts = sample.lowercased().split { !$0.isASCII || !$0.isLetter }.prefix(96)
        var groups = [Int: [(key: String, phrase: String)]]()
        for i in parts.indices {
            var joined = "", phrase = ""
            for part in parts[i...].prefix(3) {
                joined += part
                phrase += (phrase.isEmpty ? "" : " ") + part
                if joined.count > 32 { break }
                groups[joined.count, default: []].append((joined, phrase))
            }
        }
        for term in terms + tentative {
            let key = compact(term.heard)
            guard key.count >= 2 else { continue }
            if normalized.contains(key) {
                matches.append(term.line)
                if matches.count == 12 { break }
            } else if possible.count < 4, (6...32).contains(key.count), key.allSatisfy({ $0.isASCII && $0.isLetter }) {
                let limit = key.count >= 9 ? 2 : 1
                for n in (key.count-limit)...(key.count+limit) {
                    guard let group = groups[n] else { continue }
                    if let near = group.first(where: {
                        ($0.key.count >= 9 && $0.key.prefix(7) == key.prefix(7)) || Self.close($0.key, key, limit)
                    }) {
                        possible.append("\(near.phrase) => \(term.word)")
                        break
                    }
                }
            }
        }
        return Array((matches + possible).prefix(12))
    }

    static func close(_ a: String, _ b: String, _ limit: Int) -> Bool {
        let rhs = Array(b.utf8)
        var costs = Array(0...rhs.count)
        for (i, byte) in a.utf8.enumerated() {
            var diagonal = costs[0]
            costs[0] = i + 1
            for j in rhs.indices {
                let old = costs[j + 1]
                costs[j + 1] = min(old + 1, costs[j] + 1, diagonal + (byte == rhs[j] ? 0 : 1))
                diagonal = old
            }
            if costs.min()! > limit { return false }
        }
        return costs[rhs.count] <= limit
    }

    static func projectWords(name: String, files: [String], source: String) -> [String] {
        var words = [name]
        // Only extract declaration names. Never include lines, bodies, string values or paths.
        let declarations = #/(?m)^\s*(?:(?:public|private|internal|final|static|open|async|export|pub)\s+)*(?:class|struct|func|function|enum|protocol|interface|def|fn|trait|typealias)\s+([A-Za-z_][A-Za-z0-9_]*)/#
        let names = source.prefix(32768).matches(of: declarations).prefix(32).map { String($0.1) }
        for file in files.prefix(48) where !file.hasPrefix(".") {
            let path = file as NSString
            guard ["swift","rs","py","rb","kt","js","ts","tsx","jsx","go","c","h","cpp","cu","java","cs","sh","php"].contains(path.pathExtension.lowercased()) else { continue }
            words.append(path.deletingPathExtension)
        }
        words.insert(contentsOf: names, at: min(3, words.count))
        return words.filter(VoiceTerm.valid)
    }
}

struct DictationRecord: Codable, Identifiable, Equatable {
    var id = UUID()
    var date = Date()
    let raw: String
    let result: String
}

@MainActor @Observable
final class VoiceLibrary {
    static let shared = VoiceLibrary(defaults: .standard)
    let defaults: UserDefaults
    private(set) var personal: [VoiceTerm]
    private(set) var learned: [VoiceTerm]
    private var pending: [VoiceTerm]
    private(set) var history: [DictationRecord]
    var timing: (start: Int, final: Int, cleanup: Int)?
    private(set) var memories: [VoiceMemory]
    @ObservationIgnored private var learners: [UUID: Task<Void, Never>] = [:]
    static let aiKey = "voice.aiLearning"
    static let folderKey = "voice.folderOnly"
    static let snippetKey = "voice.snippets"
    static let learnKey = "voice.learn"
    static let contextKey = "voice.projectTerms"
    static let historyKey = "voice.historyEnabled"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        func read<T: Decodable>(_ key: String) -> [T] {
            guard let data = defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([T].self, from: data)) ?? []
        }
        memories = read("voice.memories")
        personal = read("voice.personal")
        learned = read("voice.learned")
        pending = read("voice.pending")
        history = defaults.bool(forKey: Self.historyKey) ? read("voice.history") : []
    }

    var snippets: [VoiceSnippet] { VoiceSnippet.parse(defaults.string(forKey: Self.snippetKey) ?? "") }

    func vocabulary(project: [String], mode: DictationMode, context: VoiceContext? = nil) -> VoiceVocabulary {
        var local = [VoiceMemory]()
        let learning = defaults.bool(forKey: Self.learnKey)
        if let context, learning {
            local = memories.filter { $0.priority(in: context) > 0 }
                .sorted { $0.priority(in: context) > $1.priority(in: context) }
        }
        return VoiceVocabulary(personal: personal + local.filter(\.confirmed).map(\.term) + (learning ? learned : []),
                               project: defaults.bool(forKey: Self.contextKey) ? project : [],
                               coding: mode == .coding,
                               tentative: local.filter { !$0.confirmed }.map(\.term))
    }

    private func storeMemories() {
        defaults.set(try? JSONEncoder().encode(memories), forKey: "voice.memories")
    }

    func manage(_ entry: VoiceMemory, confirm: Bool) {
        guard let index = memories.firstIndex(where: { $0.id == entry.id }) else { return }
        cancelLearning()
        if confirm {
            memories[index].confirmations = max(2, entry.confirmations)
            memories.removeAll { $0.id != entry.id && $0.server == entry.server &&
                $0.path == entry.path && $0.isProject == entry.isProject && $0.term.id == entry.term.id }
        }
        else { memories.remove(at: index) }
        storeMemories()
    }

    private func cancelLearning() {
        for task in learners.values { task.cancel() }
        learners.removeAll()
    }

    func remember(_ pairs: [VoiceTerm], in context: VoiceContext) {
        guard defaults.bool(forKey: Self.learnKey) else { return }
        let root = defaults.bool(forKey: Self.folderKey) ? nil : context.root
        let path = root ?? context.directory
        var seen = Set<String>()
        for term in pairs where seen.insert(term.id).inserted && !personal.contains(where: { $0.id == term.id }) {
            let matches = memories.filter { $0.server == context.server && $0.path == path &&
                $0.isProject == (root != nil) && $0.term.id == term.id }
            let previous = matches.first { $0.term.word == term.word }
            let count = (previous?.confirmations ?? 0) + 1
            // A single different spelling must not erase a confirmed correction.
            let superseded = Set(matches.filter { !$0.confirmed || count >= 2 }.map(\.id))
            memories.removeAll { superseded.contains($0.id) }
            memories.insert(VoiceMemory(id: previous?.id ?? UUID(), server: context.server, path: path,
                                        isProject: root != nil, term: term, confirmations: count), at: 0)
        }
        memories = Array(memories.prefix(400))
        storeMemories()
    }

    func confirm(_ sample: VoiceSample, final: String, judge: VoiceRefiner? = nil) {
        guard defaults.bool(forKey: Self.learnKey), final != sample.prefix + sample.cleaned else { return }
        let ai = defaults.bool(forKey: Self.aiKey) && DictationMode.current(defaults) != .raw
        let id = sample.id
        guard learners[id] == nil, learners.count < 8 else { return }
        learners[id] = Task { [weak self] in
            defer { self?.learners[id] = nil }
            let changes = await Task.detached(priority: .utility) { sample.changes(final: final) }.value
            guard let self, !Task.isCancelled, !changes.isEmpty else { return }
            guard let context = sample.context else {
                // Tryout has no project. Keep its single-spelling learning strictly local.
                if let term = VoiceTerm.correction(from: sample.prefix + sample.cleaned, to: final),
                   changes.contains(term) { learn(from: sample.prefix + sample.cleaned, to: final) }
                return
            }
            do {
                if ai, let classify = try judge ?? DeepSeekRefinement.configured(
                    data: VoiceSecret.deepseek.read(), defaults: defaults, instruction: VoiceSample.prompt
                ) {
                    let payload = String(decoding: try JSONEncoder().encode(changes), as: UTF8.self)
                    let response = try await classify(payload)
                    guard !Task.isCancelled, defaults.bool(forKey: Self.aiKey) else { return }
                    remember(VoiceSample.approved(response, from: changes), in: context)
                    return
                }
            } catch { /* Fall back to the stricter local spelling check. */ }
            guard !Task.isCancelled else { return }
            let local = await Task.detached(priority: .utility) { changes.filter(VoiceIntegrity.localCorrection) }.value
            guard !Task.isCancelled, !local.isEmpty else { return }
            remember(local, in: context)
        }
    }

    func saveWords(_ words: [VoiceTerm], automatic: [VoiceTerm]) {
        personal = words
        learned = automatic
        defaults.set(try? JSONEncoder().encode(words), forKey: "voice.personal")
        defaults.set(try? JSONEncoder().encode(automatic), forKey: "voice.learned")
    }

    func setLearning(_ enabled: Bool, ai: Bool = false) {
        cancelLearning()
        defaults.set(enabled && ai, forKey: Self.aiKey)
        defaults.set(enabled, forKey: Self.learnKey)
        if !enabled {
            memories.removeAll { !$0.confirmed }
            storeMemories()
            pending = []
            defaults.removeObject(forKey: "voice.pending")
        }
    }

    func learn(from old: String, to new: String) {
        guard defaults.bool(forKey: Self.learnKey), let term = VoiceTerm.correction(from: old, to: new),
              !personal.contains(where: { $0.id == term.id }), !learned.contains(term) else { return }
        let repeated = pending.contains(term)
        pending.removeAll { $0.id == term.id }
        if repeated {
            let existing = learned.filter { $0.id != term.id }
            saveWords(personal, automatic: [term] + existing.prefix(99))
        } else {
            pending = [term] + pending.prefix(49)
        }
        defaults.set(try? JSONEncoder().encode(pending), forKey: "voice.pending")
    }

    func record(raw: String, result: String) {
        guard defaults.bool(forKey: Self.historyKey), !raw.isEmpty,
              raw.utf8.count + result.utf8.count <= 32768 else { return }
        history.insert(DictationRecord(raw: raw, result: result), at: 0)
        if history.count > 20 { history.removeLast() }
        saveHistory()
    }

    func delete(_ record: DictationRecord? = nil) {
        history.removeAll { record == nil || record?.id == $0.id }
        saveHistory()
    }

    private func saveHistory() {
        if history.isEmpty { defaults.removeObject(forKey: "voice.history") }
        else { defaults.set(try? JSONEncoder().encode(history), forKey: "voice.history") }
    }
}
