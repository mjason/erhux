import Foundation

struct ErhuCapabilities: OptionSet, Sendable {
    let rawValue: UInt32

    static let nativeStatus = Self(rawValue: 1 << 0)
    static let inputMethod = Self(rawValue: 1 << 1)
    static let sessionResume = Self(rawValue: 1 << 2)
    static let nativeSPC = Self(rawValue: 1 << 3)
    static let nativeMetrics = Self(rawValue: 1 << 4)
    static let externalStatus = Self(rawValue: 1 << 5)

    static let tabActions = Self(rawValue: 1 << 6)
    static let taskInput = Self(rawValue: 1 << 7)
    static let nativeUI: Self = [.nativeStatus, .nativeSPC, .nativeMetrics, .externalStatus, .tabActions, .taskInput]

    var usesExternalStatus: Bool { contains([.nativeStatus, .externalStatus]) }
}

struct NativeStatusSnapshot: Equatable, Sendable {
    struct Version: Comparable, Sendable {
        let epoch: UInt64
        let revision: UInt64

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.epoch, lhs.revision) < (rhs.epoch, rhs.revision)
        }
    }

    struct Tab: Decodable, Equatable, Identifiable, Sendable {
        let id: UInt64
        let title: String
        let processName: String?
        let cwd: String?
        let activity: Activity?

        private enum CodingKeys: String, CodingKey { case id, title, processName, cwd, activity }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.protocolID(forKey: .id)
            title = try fields.decode(String.self, forKey: .title)
            processName = try fields.decodeIfPresent(String.self, forKey: .processName)
                .flatMap { NativeStatusSnapshot.displayText($0, limit: 64) }
            cwd = try fields.decodeIfPresent(String.self, forKey: .cwd).flatMap { path in
                guard path.hasPrefix("/"), path.utf8.count <= 4096 else { return nil }
                return NativeStatusSnapshot.displayText(path, limit: 4096, trim: false)
            }
            activity = try fields.decodeIfPresent(Activity.self, forKey: .activity)
        }

        var hasDefaultTitle: Bool {
            let number = title.dropFirst("Tab #".count)
            return title.isEmpty || (title.hasPrefix("Tab #") && !number.isEmpty
                && number.utf8.allSatisfy { (48...57).contains($0) })
        }

        func displayTitle(at index: Int) -> String {
            if hasDefaultTitle, let processName, !Self.shellNames.contains(processName.lowercased()) {
                return processName
            }
            return title.isEmpty ? "Tab #\(index + 1)" : title
        }

        private static let shellNames: Set<String> = [
            "sh", "bash", "zsh", "fish", "dash", "ksh", "nu", "tcsh", "pwsh"
        ]
    }

    struct Activity: Decodable, Equatable, Sendable {
        enum State: String, Sendable {
            case working, blocked, done, error
        }

        enum BlockedKind: String, Sendable {
            case permission, question, auth
        }

        let state: State?
        let app: String?
        let progress: Int?
        let kind: BlockedKind?
        let message: String?

        private enum CodingKeys: String, CodingKey { case state, app, progress, kind, message }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            state = try fields.decodeIfPresent(String.self, forKey: .state).flatMap(State.init(rawValue:))
            app = try fields.decodeIfPresent(String.self, forKey: .app)
                .flatMap { NativeStatusSnapshot.displayText($0, limit: 32) }
            let percent = try fields.decodeIfPresent(Int.self, forKey: .progress)
            progress = percent.flatMap { (0...100).contains($0) ? $0 : nil }
            kind = try fields.decodeIfPresent(String.self, forKey: .kind).flatMap(BlockedKind.init(rawValue:))
            message = try fields.decodeIfPresent(String.self, forKey: .message)
                .flatMap { NativeStatusSnapshot.displayText($0, limit: 160) }
        }
    }

    let version: Version
    let session: String
    let activeTabID: UInt64?
    let metrics: String?
    var tabs: [Tab]
    var spc: NativeSPC?
    var canMoveTab = false

    // Session switches publish an empty snapshot before the new tabs arrive.
    var hasTabs: Bool { !session.isEmpty && !tabs.isEmpty }

    var activeDirectory: String? {
        guard let activeTabID else { return nil }
        return tabs.first { $0.id == activeTabID }?.cwd
    }

    func tabTitle(at index: Int) -> String {
        let tab = tabs[index]
        guard tab.hasDefaultTitle, let path = tab.cwd else { return tab.displayTitle(at: index) }
        let components = path.split(separator: "/")
        guard !components.isEmpty else { return "/" }
        var depth = 1
        for other in tabs where other.hasDefaultTitle {
            guard let otherPath = other.cwd, otherPath != path else { continue }
            let parts = otherPath.split(separator: "/")
            while depth < components.count && components.suffix(depth) == parts.suffix(depth) {
                depth += 1
            }
        }
        return components.suffix(depth).joined(separator: "/")
    }

    struct Assembler {
        private var published: Version?
        private var assembly: (snapshot: NativeStatusSnapshot, nextPart: Int, parts: Int)?

        mutating func append(_ payload: Data) throws -> NativeStatusSnapshot? {
            let part = try JSONDecoder().decode(Part.self, from: payload)
            let snapshot = part.snapshot
            if let published, snapshot.version <= published { return nil }
            if let assembly, snapshot.version < assembly.snapshot.version { return nil }

            guard part.parts > 0, (0..<part.parts).contains(part.index) else { throw ErhuError.invalidFrame }
            if part.index == 0 {
                assembly = (snapshot, 1, part.parts)
            } else {
                guard var current = assembly, current.nextPart == part.index, current.parts == part.parts,
                      current.snapshot.version == snapshot.version, current.snapshot.session == snapshot.session,
                      current.snapshot.activeTabID == snapshot.activeTabID,
                      current.snapshot.canMoveTab == snapshot.canMoveTab, current.snapshot.metrics == snapshot.metrics else {
                    throw ErhuError.invalidFrame
                }
                current.snapshot.tabs.append(contentsOf: snapshot.tabs)
                current.nextPart += 1
                assembly = current
            }
            guard let current = assembly, current.nextPart == current.parts else { return nil }
            let complete = current.snapshot
            guard Set(complete.tabs.map(\.id)).count == complete.tabs.count else { throw ErhuError.invalidFrame }
            published = complete.version
            assembly = nil
            return complete
        }
    }

    private struct Part: Decodable {
        let snapshot: NativeStatusSnapshot
        let index: Int
        let parts: Int

        private enum CodingKeys: String, CodingKey {
            case epoch, revision, part, parts, session, activeTabId, metrics, tabs, spcPane, spc, canMoveTab
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let version = Version(epoch: try fields.protocolID(forKey: .epoch),
                                  revision: try fields.protocolID(forKey: .revision))
            let activeID = try fields.decodeIfPresent(String.self, forKey: .activeTabId)
            let metrics = try fields.decodeIfPresent(String.self, forKey: .metrics)
                .flatMap { NativeStatusSnapshot.displayText($0, limit: 128) }
            let tabs = try fields.decode([Tab].self, forKey: .tabs)
            guard activeID == nil || activeID.flatMap(UInt64.init) != nil else { throw ErhuError.invalidFrame }
            snapshot = NativeStatusSnapshot(version: version, session: try fields.decode(String.self, forKey: .session),
                                            activeTabID: activeID.flatMap(UInt64.init), metrics: metrics, tabs: tabs,
                                            spc: NativeSPC(epoch: version.epoch, tab: activeID.flatMap(UInt64.init),
                                                           pane: try? fields.decode(UInt32.self, forKey: .spcPane),
                                                           paths: try? fields.decode([String].self, forKey: .spc)),
                                            canMoveTab: try fields.decodeIfPresent(Bool.self, forKey: .canMoveTab) ?? false)
            index = try fields.decode(Int.self, forKey: .part)
            parts = try fields.decode(Int.self, forKey: .parts)
        }
    }

    private static func displayText(_ text: String, limit: Int, trim: Bool = true) -> String? {
        let scalars = text.unicodeScalars.lazy.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }.prefix(limit)
        let filtered = String(String.UnicodeScalarView(scalars))
        let value = trim ? filtered.trimmingCharacters(in: .whitespacesAndNewlines) : filtered
        return value.isEmpty ? nil : value
    }
}

struct NativeStatusResult: Decodable, Sendable {
    enum Status: String, Decodable, Sendable {
        case ok, failed
        case staleSession = "stale_session"
        case tabNotFound = "tab_not_found"
    }

    let requestId: UInt32
    let status: Status
}

/// The screen thread checks this target again just before writing to the PTY.
struct TaskInput: Encodable, Sendable {
    let instance: String
    let pane: UInt32
    let cwd, process, text: String
    let bracketed: Bool
    let generation, ended: UInt64?

    init?(_ row: TerminalTask, text: String, bracketed: Bool, command: ShellBlock? = nil) {
        guard let cwd = row.cwd, let process = row.process, row.single == true else { return nil }
        if let command {
            guard command.ended != nil, command.canRepeat(in: row), command.command == text, !bracketed else { return nil }
        } else {
            guard row.generation != nil, row.activity?.state == .done, FollowUpQueue.agent(process) else { return nil }
        }
        self.instance = row.instance
        self.pane = row.pane
        self.process = process
        self.cwd = cwd
        self.text = text
        self.bracketed = bracketed
        self.generation = command == nil ? row.generation : nil
        self.ended = command?.ended
    }

    func frame(requestID: UInt32, epoch: UInt64, tab: UInt64) -> ErhuFrame? {
        var payload = ErhuFrame.selectTab(requestID: requestID, epoch: epoch, tabID: tab).payload
        guard let body = try? JSONEncoder().encode(self), body.count + payload.count <= ErhuFrame.maxPayload else { return nil }
        payload.append(body)
        return ErhuFrame(kind: .taskInput, payload: payload)
    }
}

enum TerminalTabAction: Sendable {
    case move(anchor: UInt64, after: Bool)
    case rename(String)
    case close

    func frame(requestID: UInt32, epoch: UInt64, tab: UInt64) -> ErhuFrame? {
        var data = ErhuFrame.selectTab(requestID: requestID, epoch: epoch, tabID: tab).payload
        switch self {
        case .move(let anchor, let after):
            guard anchor != tab else { return nil }
            withUnsafeBytes(of: anchor.bigEndian) { data.append(contentsOf: $0) }
            data.append(after ? 1 : 0)
            return ErhuFrame(kind: .moveTab, payload: data)
        case .rename(let name):
            let text = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.unicodeScalars.count <= 256,
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            data.append(contentsOf: text.utf8)
            return ErhuFrame(kind: .renameTab, payload: data)
        case .close: return ErhuFrame(kind: .closeTab, payload: data)
        }
    }
}

extension ErhuFrame {
    static func metricsSubscription(_ id: UInt32) -> Self {
        var value = id.bigEndian
        return Self(kind: .metricsSubscription, payload: withUnsafeBytes(of: &value) { Data($0) })
    }

    static func spcAction(requestID: UInt32, target: NativeSPC, path: String) -> Self {
        var payload = selectTab(requestID: requestID, epoch: target.epoch, tabID: target.tab).payload
        var pane = target.pane.bigEndian
        withUnsafeBytes(of: &pane) { payload.append(contentsOf: $0) }
        payload.append(contentsOf: path.utf8)
        return Self(kind: .spcAction, payload: payload)
    }

    static func selectTab(requestID: UInt32, epoch: UInt64, tabID: UInt64) -> Self {
        var request = requestID.bigEndian
        var session = epoch.bigEndian
        var tab = tabID.bigEndian
        var payload = withUnsafeBytes(of: &request) { Data($0) }
        withUnsafeBytes(of: &session) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &tab) { payload.append(contentsOf: $0) }
        return Self(kind: .selectTab, payload: payload)
    }
}

private extension KeyedDecodingContainer {
    func protocolID(forKey key: Key) throws -> UInt64 {
        guard let id = UInt64(try decode(String.self, forKey: key)) else { throw ErhuError.invalidFrame }
        return id
    }
}
