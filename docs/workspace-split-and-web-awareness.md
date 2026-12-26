# ErhuX 工作台分栏、原生传输与网页感知升级方案

本分支（`feat/workspace-split-and-web-awareness`）与服务端 `erhu` 配套设计，目标是在不牺牲 ErhuX「原生 SwiftUI + Liquid Glass + 低延迟终端」极简质感的前提下，把 Orca 最核心的几项高价值工作流能力原生融入 ErhuX：

1. **解决“打开文件树 Shell 就消失”**：宽屏（macOS / iPad 横屏）默认纯净终端 + 可折叠文件树/更改/端口侧栏 + 可并排/可拆窗的右侧检视区（代码 / Diff / 活网页）；窄屏自动沿用现有覆盖切换。
2. **原生化 `erhu-get` / `erhu-put` / `erhu-wv`**：告别“复制路径 → 切回终端 → 手敲命令”，在文件树右键/长按或 Finder 拖放即可直接下载、上传、预览静态站点。
3. **活网页与自动端口发现**：服务端自动探测本机当前用户监听端口，客户端通过 QUIC `tunnel_pool` 零握手开销透明代理 HTTP/1.1、POST、Cookie、WebSocket 与 Vite/Next HMR。
4. **网页双向感知（Design Mode + 运行时报错 + `erhu-web`）**：
   - **人 → Agent**：在 `WKWebView` 开启元素拾取（悬停高亮、滚轮切父子层级、CSS selector + 计算样式 + React/Vue 源码提示）、多点批注托盘、局部截图，并直接联动 ErhuX 语音输入把批注发到左边终端。
   - **Agent → 网页**：自动捕获页面 `console.error` / `window.onerror` / 失败 `fetch` 一键发回终端；并响应远端 `erhu-web`（`screenshot` / `console` / `dom` / `eval` / `open` / `annotations`）反向查询。
5. **实时变更推送 & 服务端无损升级体验**：
   - 服务端 `watch` 流（Linux `inotify` + 轮询回退）实时通知文件树和 Git 变更刷新；
   - 服务端 `erhu.service` 已改为 `KillMode=process` 并持久化 `ResumeId`，重启升级不断 Zellij 会话与标签；
   - OSC 7501 透传 `blocked kind`（`permission` / `question` / `auth`）与单行 `message`，供底栏详情和系统通知使用。

---

## 与 `erhu` 服务端对齐的新增协议清单

### 1. `Workspace`（帧 32）新增 `op`

`open` 响应新增能力探测字段（旧服务端省略时默认为 `false`）：

```json
{
  "canDelete": true,
  "canManageFiles": true,
  "canTransfer": true,
  "canPreview": true,
  "canPorts": true,
  "canTunnel": true,
  "canWatch": true,
  "root": "/path/to/repo",
  "git": true,
  "branch": "main"
}
```

| `op` | 请求参数 | 流式交互协议 |
| --- | --- | --- |
| `download` | `cwd`, `path`, 可选 `client` | 服务端直接发送 `Entry(19)` + `Data(20)` 序列，以空 `Done(21)` 结束（无 16 MiB 上限）。 |
| `upload` | `cwd`, `path`(目标目录相对路径), `destination`(单个文件名), `overwrite`, 可选 `client` | 服务端返回空 `Accept(18)` → 客户端发送 `Entry` + `Data` + `Done` → 服务端原子落盘并返回空 `Done(21)`。 |
| `preview` | `cwd`, `path`(HTML 或含 `index.html` 的目录), 可选 `client` | 服务端返回 `Accept(18)` + JSON `{"entry":"<base64文件名>"}` → 复用 `Fetch(23)` / `Resource(24)` / `Data(20)` 循环直到关闭流。 |
| `ports` | 可选 `cwd`, `client` | 返回 `Data` + `Done`，JSON 数组：`[{"port":5173,"pid":123,"process":"node","cwd":"...","inWorkspace":true,"allowed":true}]`。 |
| `tunnel` | `port` | 校验放行策略后返回空 `Accept(18)`，随后该流切换为原始双向字节流直连远端 `127.0.0.1:<port>`（自动回退 `::1`）。 |
| `tunnel_pool` | `port` | 首条控制流返回空 `Accept(18)` 后保持打开；客户端可在**同一 QUIC 连接**上打开最多 30 条额外双向流，每条流直接原始桥接到目标端口（支持 HMR/WS 零额外 TLS 握手）。 |
| `watch` | `cwd`, 可选 `client` | 返回空 `Accept(18)` 后防抖推送 `Data(20)` JSON：`{"files":true,"git":false,"overflow":false,"paths":["src/main.rs"]}`。 |
| `resolvePath` | `path`(原始点击路径，支持 `~/`、绝对/相对路径、`file://` 及 `:line` / `#L10-L20`), 可选 `cwd`, `client` | 校验路径并自动识别目标所属 Git 仓库根，返回 `{"root","path","dir","git","branch","line","endLine","inActiveWorkspace"}`，同时把该 `root` 登记为已打开项目根，允许跨仓库直接审阅。 |

### 2. 原生状态快照 `activity` 新增可选字段

```json
"activity": {
  "state": "blocked",
  "app": "claude",
  "progress": null,
  "kind": "permission",
  "message": "approve Write: src/main.rs"
}
```

### 3. 服务端主动流 `Offer.action == "web"`（`erhu-web`）

1. 服务端发送 `Offer(17)`：`{"action":"web","name":"<base64 子命令>"}`（`screenshot` / `console` / `dom` / `eval` / `open` / `annotations`）。
2. ErhuX 确认有活跃网页预览（或可执行 `open`）后回复空 `Accept(18)`，否则回复 `Error(22)`。
3. 服务端发 `Data(20)`（UTF-8 JSON 请求体）+ 空 `Done(21)`。
4. ErhuX 执行后通过 `Data(20)` + 空 `Done(21)` 返回原始 PNG 字节（`screenshot`）或 UTF-8 JSON 结果。

---

## 本分支已落地的初步实现（Starter Code）

> **注意**：新增了 Swift 源文件，在 macOS 上请先运行 `xcodegen generate` 再用 Xcode 打开编译。

### 已修改的既有文件
- `Sources/Transport/ErhuNativeStatus.swift`：`Activity` 已支持解码 `kind`（`permission` / `question` / `auth`）与 `message`。
- `Sources/Review/ReviewStore.swift`：`ReviewRemote.Request` 新增 `overwrite`，新增 `DetectedPort` 与 `fetchPorts()`，`Project` 新增 `canTransfer` / `canPreview` / `canPorts` / `canTunnel` / `canWatch`。
- `Sources/Transfers/FileTransfer.swift`：新增 `FileTransfer.downloadWorkspace(...)` 与 `FileTransfer.uploadWorkspace(...)`。
- `Sources/Preview/PreviewBridge.swift`：新增 `PreviewBridge.runWorkspace(path:remote:ready:)`。
- `Sources/Transfers/RemoteOperation.swift` & `OperationSheet.swift`：兼容 `.web` 类型的 `OperationOffer`。

### 新增的模块文件（待接入主视图与精修）
- `Sources/Preview/WorkspacePortTunnel.swift`：基于 `NetworkConnection<QUIC>` + `tunnel_pool` 的本地回环 TCP 端口转发代理（原生支持 HTTP/1.1 + WebSocket + Vite/Next HMR）。
- `Sources/Preview/WebAwarenessKit.swift`：
  - `WebConsoleEntry`、`WebDesignAnnotation`、`WebAgentQuery` 数据模型；
  - `WebAwarenessKit.bootstrapScript`（注入 `WKWebView` 采集 `console.error` / `window.onerror` / `unhandledrejection` / 失败 `fetch`）；
  - `WebAwarenessKit.designModeScript`（元素悬停高亮、滚轮切父子层、CSS selector + 计算样式 + React/Vue 组件源码定位）；
  - `WebAwarenessKit.formatForTerminal(...)`（默认精简高信噪比格式，支持可选展开完整细节）。
- `Sources/Review/WorkspaceWatchClient.swift`：连接服务端 `watch` 流，持续产出防抖后的 `WorkspaceWatchEvent` 供 `ReviewStore` 自动刷新。
- `Sources/App/WorkspaceSplitLayout.swift`：宽屏可折叠左侧栏（`文件` / `更改` / `端口`）+ 中间 Shell + 右侧可拖动检视区的分栏容器骨架（窄屏自动退回现有切换模式）。
- `Sources/Terminal/TerminalLinkResolver.swift`：统一解析终端中的 OSC 8 超链接与普通文本路径/URL（支持 CJK 宽字符列宽换算、`~/...`、跨仓库路径、`:line`/`#L10-L20`、`https://...` 外链与 `http://localhost:<port>/...` 远端本地端口自动分流）。

---

## 后续在 Xcode 中的接入清单（TODO）

- [ ] **运行 `xcodegen generate`** 将新增 5 个 Swift 文件纳入 `ErhuX.xcodeproj` 并确认 macOS / iOS 双端编译通过。
- [ ] **接入终端点击路径与网页链接（`session.pendingLink`）**：
  - `.remotePath(raw, line, endLine)`：调用 `remote.resolvePath(raw)`，用返回的 `root` + `path` 在右侧检视区直接打开（支持跨仓库如 `~/dev/erhux/...`）并滚动高亮到 `line`；`.html` 自动走预览模式；
  - `.localPort(port, path, _)`：自动拉起 `WorkspacePortTunnel(remotePort: port)` 并在右侧活网页打开 `http://127.0.0.1:<localPort><path>`；
  - `.web(url)`：已在 `TerminalSession` 默认用系统浏览器打开，也可按需增加右键菜单选择「在 ErhuX 网页窗格打开」。
- [ ] **改造 `WorkspaceView.swift` 接入 `WorkspaceSplitContainer`**：
  - 将工具栏单一 `</>` 按钮拆为：左侧栏开关（文件/更改/端口，**不隐藏终端**）+ 右侧检视区开关（代码/Diff/活网页，**宽屏并排显示**，支持拆出独立窗口）；
  - 拖动分割线时对 `SwiftTerm` 的 `Resize` 上报做 ~100ms 节流，避免频繁触发远端 Zellij 重绘；
  - 在侧栏/审阅区打开时启动 `WorkspaceWatchClient`，收到 `files` / `git` 事件自动刷新列表与当前 Diff。
- [ ] **在 `ReviewView.swift` 文件树接入原生动作**：
  - 文件/目录右键 & 长按菜单：增加「插入路径到终端」「下载到本机…」「上传到此目录…」「在预览窗口打开」（当 `project.canTransfer == true` / `canPreview == true`）；
  - macOS 文件树 `.onDrop(of: [.fileURL])` 接入 `FileTransfer.uploadWorkspace`；
  - 代码/Diff 视图选区右键增加「引用选区到终端」（插入 `@<path>:L<start>-L<end>`，并可选唤起语音草稿）。
- [ ] **在 `ReviewPreview.swift` / `PreviewWindow.swift` 接入活网页与网页感知**：
  - 端口页点击检测到的端口 → 启动 `WorkspacePortTunnel(port:remote:)` 并在右侧 `WKWebView`（或一键系统浏览器）打开 `http://127.0.0.1:<localPort>`；
  - 注入 `WebAwarenessKit.bootstrapScript` 与 `designModeScript`，底栏显示控制台错误计数角标 & 「拾取元素 / 批注托盘」按钮，点击「发送到终端」直接写入当前 `TerminalSession`（或联动语音输入框）；
  - 接入 `erhu-web`（`RemoteOperation` 收到 `.web` 时，无需弹窗直接路由给当前活跃 `WKWebView` 完成 `screenshot` / `console` / `dom` / `eval` / `open` / `annotations`）。
- [ ] **OSC 7501 详情与通知**：
  - 标签栏长按/悬停显示 `activity.kind` 与 `activity.message`；
  - 后台窗口或非当前标签状态变为 `.blocked` / `.done` / `.error` 时发送 `UNUserNotificationCenter` 本地通知。
