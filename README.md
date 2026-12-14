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
- macOS 26 和 iOS 26 及更新版本连接支持原生状态栏的 Erhu 服务时，点击底部标签切换终端。默认标签优先显示工作目录，同名目录会补充上级路径，手动设置的标签名保持不变。iOS 上可左右滑动标签栏，或点右侧列表查看并切换全部标签。长按标签可查看详情或复制完整路径，点连接图标查看会话和资源信息。可上报 OSC 7501 且由服务端同步的程序会在标签上显示工作中、等待操作、完成或失败。服务端或会话布局未启用原生状态栏时，继续使用终端内嵌栏。

macOS 连接 Erhu 0.1.1 或更新版本时，打开 SPC 菜单会临时切换到系统的 ASCII 输入源。退出菜单、终端失焦或断开连接时恢复原输入源。可在单台服务器的连接设置中关闭「SPC 自动切换输入法」。iOS 继续使用当前系统键盘。

SwiftTerm 在终端视图进入窗口后启用 Metal，状态标记显示实际渲染后端。终端内置 18 pt ErhuX Terminal，源自 [JetBrains Mono NL Nerd Font Mono](https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.5.1)。盲文点阵使用圆点，文字、图标和字宽沿用原字体，中文使用苹方回退。macOS 的透明终端窗口以 GlassTerm 为设计参考。

重新生成字体时，解压 Nerd Fonts v3.5.1 的 `JetBrainsMono.zip`，在安装了 fontTools 的 Python 环境中运行 `python3 Scripts/build-terminal-fonts.py <解压目录> Resources`。

按键、鼠标、粘贴和终端查询回复会排入同一个终端发送队列。持续输出由后台队列按原字节顺序分批交给 SwiftTerm 解析，QUIC 对接收积压做流控。主线程负责输入事件和界面更新。文件传输和网页预览使用独立的 QUIC 流。

iPhone 和 iPad 上，点工具栏的双页图标进入本地选择模式，双击选词后拖动调整范围，点“复制”或“取消”退出。已有选区时点双页图标可直接复制。点剪贴板图标或按 ⌘V 粘贴文本。

在 iOS 26 或更新版本连接支持剪贴板上传的 Erhu 服务器后，截图选“拷贝并删除”，回到终端点剪贴板图标即可上传图片。长按该图标也可从相册或“文件”选取附件。上传成功后只插入远端路径，不自动回车。点上传中的进度图标可取消，切换原生标签或断开连接也会取消待插入的路径。单个附件上限 20 MiB，剪贴板和相册图片按转换后的 PNG 大小计算。

远端程序可以通过 OSC 52 写入系统剪贴板中的文本。粘贴由用户在本地触发，macOS 使用 ⌘V。远端程序启用鼠标上报时，通常可按住 Shift 拖动来做本地文本选择，再按 ⌘C 复制。

## 文件和网页

在已连接的 Erhu 窗格执行以下命令。文件和预览需要 macOS 26 或 iOS 26 及更新版本。

- `erhu-get ./dist` 在本机选择保存目录，下载文件或目录。
- `erhu-put ./assets` 在本机选择要上传的文件或目录。
- `erhu-wv ./dist/index.html &` 用内嵌浏览器打开远端网页。浏览器通过仅绑定本机回环地址的 HTTP 入口加载，页面资源通过已认证的 `erhu/2` QUIC 连接获取，预览使用临时 WebKit 会话，关闭时清理。

macOS 26 或更新版本连接支持剪贴板文件上传的 Erhu 服务端后，可以在 Finder 选中文件按 ⌘C，再在当前 Codex CLI 输入框按 ⌘V。ErhuX 上传文件并插入远端路径。Codex 将支持的图片显示为 `[Image #1]` 一类的附件标记，普通文件以路径引用加入提示。剪贴板截图也可以直接粘贴。确认输入框内容后按 Enter 发送。每个文件最多 20 MiB，远端临时文件保留一小时或直到服务正常退出。

同一会话有多个客户端时，用服务器菜单的「复制客户端名称」取得名称，再给远端命令加上 `--to 客户端名称`。
