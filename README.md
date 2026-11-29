# ErhuX

ErhuX 是 macOS 和 iOS 的 Erhu 终端客户端。两个平台共用 `erhu/2` 连接层，分别用 AppKit 和 UIKit 的 SwiftTerm 视图渲染终端。

## 构建

用 Xcode 26 或更新版本打开 `ErhuX.xcodeproj`，选择 `ErhuX-macOS` 或 `ErhuX-iOS` scheme。首次构建时，Xcode 会下载 SwiftTerm，并提示信任其 Swift Package 构建插件。macOS target 另依赖 Sparkle。使用 `project.yml` 修改工程配置后，运行 `xcodegen generate`。

部署目标为 macOS 14 和 iOS 17。Liquid Glass 用于 macOS 26 和 iOS 26 及更新版本。安装到 iPhone 或 iPad 真机时，需要在 Xcode 中为 iOS target 设置开发团队。

## 发布 macOS 和自动更新

在 GitHub Releases 下载并安装首个正式 macOS 版本。ErhuX 会定期检查更新，也可以从「ErhuX → 检查更新…」手动检查。

每次发布前把源代码推送到 `main`。在 [Actions → Release macOS](https://github.com/mjason/erhux/actions/workflows/release-macos.yml) 点击 **Run workflow**，填写版本号和递增的构建号，并选择 `publish`。也可以从 GitHub CLI 触发。

```sh
gh workflow run release-macos.yml --ref main -f version=0.1.1 -f build=2 -f mode=publish
```

`verify` 验证 macOS 通用构建，不使用发布凭据。`sign` 验证 Developer ID 签名、Apple 公证和 Sparkle 签名。`publish` 还会发布兼容 Apple Silicon 与 Intel 的 ZIP，核对 GitHub 上的下载包摘要，并更新 Sparkle 更新源。这三种模式均只构建 macOS。

签名和发布使用 GitHub 的 `macos-release` 环境。环境变量 `APPLE_TEAM_ID` 填 Apple Developer 团队 ID。签名凭据保存在该环境的 Secrets。

| Secret | 内容 |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | 含私钥的 Developer ID Application `.p12` 的 Base64 |
| `DEVELOPER_ID_P12_PASSWORD` | 上述 `.p12` 的导出密码 |
| `NOTARY_API_KEY` | 用于公证的 App Store Connect 团队 API 私钥 `.p8` 文件内容 |
| `NOTARY_KEY_ID` / `NOTARY_ISSUER_ID` | 上述 API 密钥的 Key ID 和 Issuer ID |
| `SPARKLE_ED25519_PRIVATE_KEY` | 与现有版本内置公钥配对的 Sparkle 私钥 |

如果 GitHub Release 已发布但更新源提交失败，可以从失败记录下载 `macos-release-recovery`，用该 ZIP 和 Sparkle 签名修复更新源。若 `main` 仍指向这次发布的源代码提交，从该提交运行 `Scripts/publish-macos.sh <版本> <构建号> <解压目录>` 即可重试，只会复用同一提交和摘要的 Release。

## 连接和切换

- 首次点击「连接 Erhu」，填写访问令牌并按需导入服务端提供的 `ca.pem`。预填地址是当前设备的 `127.0.0.1:28473`。如果 Erhu 服务运行在另一台设备上，请填写那台设备的地址。每台服务器可单独命名，令牌存入本机钥匙串。
- macOS 使用「文件 → 连接服务器」为所选服务器打开独立窗口。按 Command–N 可打开新窗口并选择服务器。
- iOS 从顶部「服务器」菜单切换连接。切换时分离原终端，服务端会话继续运行。iOS 连接局域网服务器时需允许本地网络访问。
- 「会话列表」列出服务器上正在运行的会话。iOS 终端工具栏提供 SPC（Ctrl-D）、Esc、Tab、Ctrl-C 和方向键。
- macOS 和 iOS 默认打开终端。点击状态栏的「Codex」可浏览当前服务器的对话摘要。手动选择「继续对话」后可加载历史、发送消息和查看实时输出。「释放控制」会让出对话，运行中的回合可以继续。此功能需要支持 Codex QUIC 协议的 Erhu 服务。

Codex 工作区的消息和输入组件源自 [CodexKit](https://github.com/timazed/CodexKit/tree/02ac1f0503a70d0291a58358e465fa169021504d/DemoApp/CodexKitIOSDemo/Shared)。消息栏宽度、Markdown 排版和输入框聚焦效果移植自 [JohnnyBot](https://github.com/mjason/JohnnyBot/tree/8e94db6e6e1d152de587e7263b2211c0f8f1854d/JohnnyBot)。历史消息与流式回复使用微软的 [SwiftStreamingMarkdown](https://github.com/microsoft/SwiftStreamingMarkdown) 渲染。

macOS 连接 Erhu 0.1.1 或更新版本时，打开 SPC 菜单会临时切换到系统的 ASCII 输入源。退出菜单、终端失焦或断开连接时恢复原输入源。可在单台服务器的连接设置中关闭「SPC 自动切换输入法」。iOS 继续使用当前系统键盘。

SwiftTerm 在终端视图进入窗口后启用 Metal，状态标记显示实际渲染后端。终端内置 18 pt ErhuX Terminal，源自 [JetBrains Mono NL Nerd Font Mono](https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.5.1)。盲文点阵使用圆点，文字、图标和字宽沿用原字体，中文使用苹方回退。macOS 的透明终端窗口以 GlassTerm 为设计参考。

重新生成字体时，解压 Nerd Fonts v3.5.1 的 `JetBrainsMono.zip`，在安装了 fontTools 的 Python 环境中运行 `python3 Scripts/build-terminal-fonts.py <解压目录> Resources`。

按键、粘贴和终端查询回复会立即排入同一个终端发送队列。持续输出按原字节顺序分批交给 SwiftTerm，并由 QUIC 对接收积压做流控，给键盘和窗口事件留出处理时间。文件传输和网页预览继续使用独立的 QUIC 流。

远端程序可以通过 OSC 52 写入系统剪贴板中的文本。粘贴由用户在本地触发，macOS 使用 ⌘V。远端程序启用鼠标上报时，通常可按住 Shift 拖动来做本地文本选择，再按 ⌘C 复制。

## 文件和网页

在已连接的 Erhu 窗格执行以下命令。文件和预览需要 macOS 26 或 iOS 26 及更新版本。

- `erhu-get ./dist` 在本机选择保存目录，下载文件或目录。
- `erhu-put ./assets` 在本机选择要上传的文件或目录。
- `erhu-wv ./dist/index.html &` 用内嵌浏览器打开远端网页。浏览器通过仅绑定本机回环地址的 HTTP 入口加载，页面资源通过已认证的 `erhu/2` QUIC 连接获取，预览使用临时 WebKit 会话，关闭时清理。

同一会话有多个客户端时，用服务器菜单的「复制客户端名称」取得名称，再给远端命令加上 `--to 客户端名称`。
