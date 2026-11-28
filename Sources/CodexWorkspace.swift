import SwiftUI

struct CodexThread: Identifiable {
    let id: String
    let title: String
    let preview: String
    let directory: String
    let status: String

    init?(_ value: CodexObject) {
        guard let id = value["id"] as? String else { return nil }
        self.id = id
        preview = value["preview"] as? String ?? ""
        title = (value["name"] as? String)?.nonEmpty ?? preview.nonEmpty ?? "未命名对话"
        directory = value["cwd"] as? String ?? ""
        status = (value["status"] as? CodexObject)?["type"] as? String ?? ""
    }
}

struct CodexMessage: Identifiable {
    let id: String
    let isUser: Bool
    var text: String

    init(id: String, isUser: Bool, text: String) {
        self.id = id
        self.isUser = isUser
        self.text = text
    }

    init?(_ item: CodexObject) {
        guard let id = item["id"] as? String else { return nil }
        switch item["type"] as? String {
        case "agentMessage":
            self.init(id: id, isUser: false, text: item["text"] as? String ?? "")
        case "userMessage":
            let content = item["content"] as? [CodexObject] ?? []
            self.init(id: id, isUser: true, text: content.compactMap { $0["text"] as? String }.joined(separator: "\n"))
        default:
            return nil
        }
    }
}

struct CodexApproval: Identifiable {
    let id: String
    let requestID: Any
    let heading: String
    let detail: String
    let decisions: [String]

    init?(_ request: CodexObject) {
        guard let id = request["id"], let method = request["method"] as? String else { return nil }
        self.id = Self.key(id)
        requestID = id
        let params = request["params"] as? CodexObject ?? [:]
        let details = [params["reason"], params["command"], params["cwd"], params["grantRoot"]]
            .compactMap { $0 as? String }
        switch method {
        case "item/commandExecution/requestApproval":
            heading = "命令审批"
            let offered = params["availableDecisions"] as? [Any] ?? ["accept", "decline", "cancel"]
            decisions = offered.compactMap { $0 as? String }.filter { ["accept", "decline", "cancel"].contains($0) }
        case "item/fileChange/requestApproval":
            heading = "文件变更审批"
            decisions = ["accept", "decline", "cancel"]
        default:
            heading = method
            decisions = []
        }
        detail = details.joined(separator: "\n")
    }

    static func key(_ value: Any) -> String {
        if let string = value as? String { return "string:\(string)" }
        return "number:\(value)"
    }
}

@MainActor
@Observable
final class CodexWorkspace {
    private let profile: ServerProfile
    private var connection: CodexConnection?
    private var listCursor: String?
    private var historyCursor: String?
    private var eventCursor: CodexObject?
    private var completedMessages: Set<String> = []

    private(set) var threads: [CodexThread] = []
    private(set) var selected: CodexThread?
    private(set) var messages: [CodexMessage] = []
    private(set) var approvals: [CodexApproval] = []
    private(set) var ready = false
    private(set) var connecting = false
    private(set) var listing = false
    private(set) var controlling = false
    private(set) var claiming = false
    private(set) var loadingHistory = false
    private(set) var sending = false
    private(set) var activeTurn: String?
    private(set) var replyingTo: Set<String> = []
    var error: String?
    var draft = ""

    var hasMoreThreads: Bool { listCursor != nil }
    var hasMoreHistory: Bool { historyCursor != nil }

    init(profile: ServerProfile) { self.profile = profile }

    func connect() {
        guard connection == nil else { return }
        error = nil
        do {
            guard let token = try profile.token() else {
                throw ErhuError.server("请先在服务器设置中保存访问令牌。")
            }
            connecting = true
            let connection = CodexConnection(profile: profile, token: token, onReady: { [weak self] in
                guard let self else { return }
                connecting = false
                ready = true
                loadThreads()
            }, onEvent: { [weak self] in
                self?.apply($0)
            }, onClose: { [weak self] error in
                self?.disconnect()
                self?.error = error.localizedDescription
            })
            self.connection = connection
            connection.start()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func disconnect() {
        connection?.close()
        connection = nil
        ready = false
        connecting = false
        listing = false
        claiming = false
        controlling = false
        loadingHistory = false
        sending = false
        approvals = []
        replyingTo = []
    }

    func loadThreads(more: Bool = false) {
        guard let connection, ready, !listing else { return }
        listing = true
        error = nil
        var params: CodexObject = ["limit": 30, "sortKey": "updated_at", "sourceKinds": ["cli", "vscode", "appServer"]]
        if more, let listCursor { params["cursor"] = listCursor }
        connection.request("thread/list", params: params) { [weak self] result in
            guard let self else { return }
            listing = false
            switch result {
            case .success(let value):
                let rows = (value["data"] as? [CodexObject] ?? []).compactMap(CodexThread.init)
                if !more { threads.removeAll() }
                let existing = Set(threads.map(\.id))
                threads.append(contentsOf: rows.filter { !existing.contains($0.id) })
                listCursor = value["nextCursor"] as? String
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }

    func select(_ thread: CodexThread?) {
        guard selected?.id != thread?.id else { return }
        if controlling || claiming { release() }
        selected = thread
        messages = []
        completedMessages = []
        activeTurn = nil
        eventCursor = nil
        historyCursor = nil
        draft = ""
        error = nil
    }

    func claim() {
        guard let id = selected?.id, !controlling, !claiming, let connection, ready else { return }
        error = nil
        claiming = true
        var params: CodexObject = ["threadId": id]
        if let eventCursor { params["after"] = eventCursor }
        connection.request("erhu/attach", params: params) { [weak self] result in
            guard let self else { return }
            claiming = false
            switch result {
            case .failure(let failure):
                error = (failure as? CodexRPCError)?.code == "thread_busy"
                    ? "另一台设备正在操作此对话。请在原设备释放控制后重试。"
                    : failure.localizedDescription
            case .success(let value):
                controlling = true
                let session = value["session"] as? CodexObject ?? [:]
                let thread = session["thread"] as? CodexObject ?? [:]
                let turns = thread["turns"] as? [CodexObject] ?? []
                let needsHistory = value["historyRequired"] as? Bool == true
                if needsHistory {
                    messages = []
                    completedMessages = []
                    historyCursor = nil
                    activeTurn = nil
                }
                mergeHistory(turns)
                if let running = turns.last(where: { $0["status"] as? String == "inProgress" })?["id"] as? String {
                    activeTurn = running
                }
                replaceApprovals(value["pending"] as? [CodexObject] ?? [])
                for event in value["events"] as? [CodexObject] ?? [] { apply(event) }
                guard controlling else { return }
                eventCursor = value["cursor"] as? CodexObject
                if needsHistory { loadHistory() }
            }
        }
    }

    func release() {
        disconnect()
        connect()
    }

    func loadHistory(older: Bool = false, limit: Int = 16) {
        guard controlling, let connection, !loadingHistory else { return }
        loadingHistory = true
        var params: CodexObject = ["limit": limit, "sortDirection": "desc", "itemsView": "full"]
        if older, let historyCursor { params["cursor"] = historyCursor }
        connection.request("thread/turns/list", params: params) { [weak self] result in
            guard let self else { return }
            loadingHistory = false
            switch result {
            case .success(let page):
                let turns = page["data"] as? [CodexObject] ?? []
                mergeHistory(Array(turns.reversed()))
                historyCursor = page["nextCursor"] as? String
            case .failure(let failure):
                if (failure as? CodexRPCError)?.code == "response_too_large", limit > 1 {
                    loadHistory(older: older, limit: max(1, limit / 2))
                } else if messages.isEmpty || older {
                    error = failure.localizedDescription
                }
            }
        }
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard controlling, !sending, activeTurn == nil, !text.isEmpty, let connection else { return }
        sending = true
        error = nil
        let submittedDraft = draft
        connection.request("turn/start", params: ["input": [["type": "text", "text": text, "text_elements": []]]]) { [weak self] result in
            guard let self else { return }
            sending = false
            switch result {
            case .success(let value):
                if draft == submittedDraft { draft = "" }
                if let turn = value["turn"] as? CodexObject {
                    updateTurn(turn)
                }
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }

    func interrupt() {
        guard controlling, let activeTurn else { return }
        connection?.request("turn/interrupt", params: ["turnId": activeTurn], completion: reportFailure)
    }

    func reply(_ approval: CodexApproval, decision: String) {
        guard controlling, let connection, approval.decisions.contains(decision),
              replyingTo.insert(approval.id).inserted else { return }
        connection.request("erhu/reply", params: ["requestId": approval.requestID, "result": ["decision": decision]]) { [weak self] result in
            guard let self, case .failure = result else { return }
            replyingTo.remove(approval.id)
            reportFailure(result)
        }
    }

    private func reportFailure(_ result: Result<CodexObject, Error>) {
        if case .failure(let failure) = result { error = failure.localizedDescription }
    }

    func isStreaming(_ message: CodexMessage) -> Bool {
        controlling && activeTurn != nil && !message.isUser && !completedMessages.contains(message.id)
    }

    private func mergeHistory(_ turns: [CodexObject]) {
        var existing = Set(messages.map(\.id))
        var older: [CodexMessage] = []
        for turn in turns {
            let items = (turn["items"] as? [CodexObject] ?? []).compactMap(CodexMessage.init)
            if turn["status"] as? String != "inProgress" {
                for item in items {
                    completedMessages.insert(item.id)
                    if let index = messages.firstIndex(where: { $0.id == item.id }) {
                        messages[index] = item
                    }
                }
            }
            older.append(contentsOf: items.filter { existing.insert($0.id).inserted })
        }
        messages.insert(contentsOf: older, at: 0)
    }

    private func replaceApprovals(_ requests: [CodexObject]) {
        approvals = requests.compactMap(CodexApproval.init)
    }

    private func updateTurn(_ turn: CodexObject) {
        let id = turn["id"] as? String
        if turn["status"] as? String == "inProgress" { activeTurn = id }
        else if activeTurn == id { activeTurn = nil }
    }

    private func apply(_ event: CodexObject) {
        guard let method = event["method"] as? String else { return }
        if method == "erhu/serverClosed" || method == "erhu/resyncRequired" {
            disconnect()
            error = method == "erhu/serverClosed" ? "主机上的 Codex 已停止。" : "事件需要重新同步，请重新连接。"
            return
        }
        guard controlling else { return }
        let params = event["params"] as? CodexObject ?? [:]
        if event["id"] != nil, let approval = CodexApproval(event) {
            if !approvals.contains(where: { $0.id == approval.id }) { approvals.append(approval) }
        } else {
            switch method {
            case "turn/started", "turn/completed":
                if let turn = params["turn"] as? CodexObject { updateTurn(turn) }
            case "item/started", "item/completed":
                if let item = params["item"] as? CodexObject, let message = CodexMessage(item), !message.text.isEmpty {
                    if method == "item/completed" { completedMessages.insert(message.id) }
                    else if completedMessages.contains(message.id) { break }
                    if let index = messages.firstIndex(where: { $0.id == message.id }) { messages[index] = message }
                    else { messages.append(message) }
                }
            case "item/agentMessage/delta":
                if let id = params["itemId"] as? String, !completedMessages.contains(id),
                   let delta = params["delta"] as? String {
                    if let index = messages.firstIndex(where: { $0.id == id }) { messages[index].text += delta }
                    else { messages.append(CodexMessage(id: id, isUser: false, text: delta)) }
                }
            case "serverRequest/resolved":
                if let id = params["requestId"] {
                    let key = CodexApproval.key(id)
                    approvals.removeAll { $0.id == key }
                    replyingTo.remove(key)
                }
            case "error":
                error = (params["error"] as? CodexObject)?["message"] as? String
            default:
                break
            }
        }
        if let seq = event["seq"] as? UInt64, eventCursor != nil { eventCursor?["seq"] = seq }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
