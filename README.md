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
- iPhone 和 iPad 短暂切走会保留原连接。若挂起期间断线，支持会话恢复的服务端会检查同一会话是否已有其他 Erhu 远端客户端。空闲时自动接回，网络暂不可用时最多尝试 5 次。使用原生状态栏时会尝试恢复上次的会话和标签。
- 若其他设备或窗口正在使用同一会话，点「重新连接」可共享终端，可能改变对方的显示尺寸。手动分离、其他设备接管、旧服务端未协商恢复能力或恢复标识失效时，需手动连接。系统恢复已有窗口时会复用该窗口的恢复标识，访问令牌仍存放在钥匙串中。
- 「会话列表」列出服务器上正在运行的会话。iOS 终端工具栏提供 SPC（Ctrl-D）、Esc、Tab、Ctrl-C 和方向键。
- macOS 26 和 iOS 26 及更新版本连接支持原生状态栏的 Erhu 服务时，点击底部标签切换终端。默认标签优先显示工作目录，同名目录会补充上级路径，手动设置的标签名保持不变。iOS 上可左右滑动标签栏，或点右侧列表查看并切换全部标签。长按标签可查看详情或复制完整路径，点连接图标查看会话和资源信息。可上报 OSC 7501 且由服务端同步的程序会在标签上显示工作中、等待操作、完成或失败。服务端或会话布局未启用原生状态栏时，继续使用终端内嵌栏。

macOS 连接 Erhu 0.1.1 或更新版本时，打开 SPC 菜单会临时切换到系统的 ASCII 输入源。退出菜单、终端失焦或断开连接时恢复原输入源。可在单台服务器的连接设置中关闭「SPC 自动切换输入法」。iOS 继续使用当前系统键盘。

SwiftTerm 在终端视图进入窗口后启用 Metal，状态标记显示实际渲染后端。终端内置 18 pt ErhuX Terminal，源自 [JetBrains Mono NL Nerd Font Mono](https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.5.1)。盲文点阵使用圆点，文字、图标和字宽沿用原字体，中文使用苹方回退。macOS 的透明终端窗口以 GlassTerm 为设计参考。

重新生成字体时，解压 Nerd Fonts v3.5.1 的 `JetBrainsMono.zip`，在安装了 fontTools 的 Python 环境中运行 `python3 Scripts/build-terminal-fonts.py <解压目录> Resources`。

按键、鼠标、粘贴和终端查询回复会排入同一个终端发送队列。持续输出由后台队列按原字节顺序分批交给 SwiftTerm 解析，QUIC 对接收积压做流控。主线程负责输入事件和界面更新。文件传输和网页预览使用独立的 QUIC 流。

iPhone 和 iPad 上，点工具栏的双页图标进入本地选择模式，双击选词后拖动调整范围，点“复制”或“取消”退出。已有选区时点双页图标可直接复制。点剪贴板图标或按 ⌘V 粘贴文本。

在 iOS 26 或更新版本连接支持剪贴板上传的 Erhu 服务器后，截图选“拷贝并删除”，回到终端点剪贴板图标即可上传图片。长按该图标也可从相册或“文件”选取附件。上传成功后只插入远端路径，不自动回车。点上传中的进度图标可取消，切换原生标签或断开连接也会取消待插入的路径。单个附件上限 20 MiB，剪贴板和相册图片按转换后的 PNG 大小计算。

远端程序可以通过 OSC 52 写入系统剪贴板中的文本。粘贴由用户在本地触发，macOS 使用 ⌘V。远端程序启用鼠标上报时，通常可按住 Shift 拖动来做本地文本选择，再按 ⌘C 复制。

## 语音输入

Mac 从「ErhuX → 设置…」进入（⌘,），iPad 和 iPhone 从右上角菜单的「本机设置 → 语音输入设置…」进入。点击「保存并试用语音输入」即可录音、编辑和复制，无需连接 Erhu 服务器。默认使用 Apple 本机识别，无需 API Key。部分设备需先下载语言包或开启系统听写。如果本机识别不可用，应用会提示你检查设置，不会自动把声音发到云端。

- iPad 和 iPhone 轻点麦克风开始录音，再点一次结束录音并校对。录音时麦克风变红，上方显示计时和转写预览，点 × 仅取消本段。首次授权后请再点一次麦克风。Mac 默认按住 ⌃⇧V 说话，松开结束。
- Mac 在「终端快捷键」中可选左侧或右侧的 Shift、Command、Option 单键，也可自定义组合键。单键按下立即录音，松开结束。用选中的键按其他快捷键时也会录音，建议选择平时少用的一侧。
- 结束录音后可以校对、继续录音补充，或最小化草稿回到终端和文件界面复制文字。点击波形图标恢复草稿。
- 连接终端后发起的语音输入支持「插入终端」。插入时会把换行和制表符转为空格，不会自动回车。切换原生标签后须回到原标签才能插入。连接重建后可复制草稿手动粘贴。
- 使用豆包时，选择火山引擎豆包实时识别 2.0，选择已开通的小时版或并发版，填入火山引擎语音 API Key。密钥保存在本机钥匙串。录音期间声音会直接发送给火山引擎。

## 文件和网页

在已连接的 Erhu 窗格执行以下命令。文件和预览需要 macOS 26 或 iOS 26 及更新版本。

- `erhu-get ./dist` 在本机选择保存目录，下载文件或目录。
- `erhu-put ./assets` 在本机选择要上传的文件或目录。
- `erhu-wv ./dist/index.html &` 用内嵌浏览器打开远端网页。浏览器通过仅绑定本机回环地址的 HTTP 入口加载，页面资源通过已认证的 `erhu/2` QUIC 连接获取，预览使用临时 WebKit 会话，关闭时清理。

macOS 26 或更新版本连接支持剪贴板文件上传的 Erhu 服务端后，可以在 Finder 选中文件按 ⌘C，再在当前 Codex CLI 输入框按 ⌘V。ErhuX 上传文件并插入远端路径。Codex 将支持的图片显示为 `[Image #1]` 一类的附件标记，普通文件以路径引用加入提示。剪贴板截图也可以直接粘贴。确认输入框内容后按 Enter 发送。每个文件最多 20 MiB，远端临时文件保留一小时或直到服务正常退出。

同一会话有多个客户端时，用服务器菜单的「复制客户端名称」取得名称，再给远端命令加上 `--to 客户端名称`。

## 代码审阅

在 macOS 26 或 iOS 26 及以上版本，连接终端后按工具栏的 `</>` 进入审阅。Mac 可按住 Command 单击常见文件路径，iPad 可点按。路径识别按可见终端行匹配，跨行路径、空格及宽字符可能影响识别。终端在后台继续运行。进入审阅时，服务端会读取当前标签页中聚焦窗格的工作目录。打开 Git 项目时，文件树从仓库根目录开始。其他目录则直接显示当前目录。切换标签或执行 `cd` 后重新进入审阅即可切换项目。

服务端可选设置 `ERHU_WORKSPACE_ROOT` 限制范围。没有原生目录信息的布局需要显式设置该目录。Erhu 0.1.11 仍要求设置此变量，升级至 0.1.12 或更新版本后即可自动识别目录，兼容 ErhuX 0.1.19。

- 点击工具栏的终端图标回到当前命令行。外接键盘可用 <kbd>Control</kbd> + <kbd>`</kbd> 在终端和审阅之间切换，按 ⌘F 查找文件内文本。编辑中临时返回终端会在当前窗口内保留草稿，切换服务器或关闭窗口前请先保存。
- 从「文件」打开源码或预览，从「更改」打开差异。每个文件占一个标签，同名文件附带目录。左右滑动标签栏或用右侧下拉菜单切换。右键或长按标签可关闭其他标签或全部关闭。Mac 可用 Control-Tab 和 Control-Shift-Tab 前后切换，用 ⌘1 至 ⌘9 跳到对应文件。文件树按目录加载，筛选用于当前展开的条目。
- 文件名显示不全时，Mac 上将鼠标悬停在文件、目录或文件标签上，iPad 和 iPhone 上长按即可查看全名和所在目录。右键或长按可复制名称、相对路径或远端绝对路径。
- 在「文件」树里右键或长按文件夹，可以新建文件或文件夹，筛选框旁的「…」可操作项目根目录。文件、文件夹和文件标签支持重命名、创建副本、剪切和复制。剪切后原项目变淡，选目标文件夹粘贴，或选择「取消剪切」。在文件上粘贴会放入该文件所在目录。遇到同名项目可以换名粘贴，已有内容不会被覆盖。
- 文件剪贴板只在当前远端工作区内有效，和系统文字剪贴板分开。复制使用服务端已保存的内容，包括目录中的隐藏和忽略文件。移动或重命名会同步更新打开的标签和草稿。需要支持文件管理的 Erhu 服务端，升级后重新进入代码审阅。
- 在「文件」树里右键或长按文件及文件夹，也可在文件标签上选择「删除文件…」。核对远端完整路径后再确认。**永久删除不会进入废纸篓，删除文件夹会包含未展开、隐藏和 Git 忽略的内容。** 请先保存或放弃目标下的草稿。删除成功后相关标签自动关闭，Git 跟踪的文件仍可在「更改」中查看删除差异。需要支持删除的 Erhu 服务端。
- 支持忽略状态的服务端会通过 Git 判断哪些文件和目录应当置灰。它们仍可打开，旧服务端则按普通条目展示。箭头按变更块跳转，放大镜按文本查找。
- 标签记住查看模式、源码和差异的滚动位置及高亮行。蓝点表示有未保存的修改，切换标签会保留草稿。关闭带蓝点的标签前会要求确认。草稿仅保留在当前窗口内，切换服务器或关闭窗口前请先保存。
- 工作区对比 HEAD 与当前文件，另列未跟踪文件。「上次提交」比较 HEAD 的第一父提交和 HEAD。点「记录本轮起点」后再让 AI 工作，返回时查看「本轮修改」。它比较快照后的全部变化，不能区分作者。快照仅在当前审阅会话保留引用，未忽略的新文件也会写入 Git 对象库。快照操作及其比较可能较慢。
- 默认只读，点铅笔编辑 UTF-8 文件。保存会检查原文并用同目录临时文件替换，冲突时保留草稿。文件读取限 16 MiB，编辑限 2 MiB，差异输入限 3 MiB。超过约 30 万个 UTF-16 单元以纯文本呈现。源码和差异由系统 TextKit 2 排版，Neon 提供高亮标记。源码、Git 差异和 Markdown 预览中的语言代码块统一由本机 Tree-sitter 解析。编辑时复用当前文档的语法树。差异按块分别解析旧版和新版，缺少上下文时着色可能不完整。未识别的语言使用纯文本。
- 支持 Swift、Python、Ruby、Rust、C、C++、CUDA（.cu 和 .cuh）、Objective-C、JavaScript、TypeScript、TSX、Go、Java、C#、PHP、HTML、CSS、Scala、Lua、Bash、Markdown、YAML、TOML、SQL、JSON 和 `.gitignore`。
- Markdown 内置目录、KaTeX、Mermaid、代码复制。打开 HTML 文件时默认运行 JavaScript，与 `erhu-wv` 共用本机回环 HTTP 预览，以 HTML 所在目录为站点根，可读取该目录及其子目录内的数据，不允许加载外部脚本。可在「更多操作」中关闭当前页的 JavaScript，设置保留至关闭该标签。SVG 和开发服务器预览仍需手动启用脚本。自动刷新检查当前文档，单独改动样式或图片可手动刷新。
- 可选设置服务端 `ERHU_PREVIEW_PORTS=3000,5173`，从更多菜单选择「开发服务器」。仅对允许端口执行回环地址 HTTP GET，通过 QUIC 返回页面及资源。服务端需安装 curl。不转发 Cookie、登录信息、POST、WebSocket 或 HMR。带后端 API 或需要完整浏览器环境的应用可能需要额外适配。

Markdown 渲染资源随应用打包。需要重新生成时运行 `sh Scripts/ReviewWeb/build.sh`。语法包按提交锁定。部分上游包在 Xcode 解析清单时会漏编扫描器，更新版本后需运行 `python3 Scripts/sync-review-grammars.py <SourcePackages/checkouts>` 同步扫描器及许可证。依赖声明见 Resources/ReviewDependencies.txt、Resources/GrammarLicenses.txt 和 Resources/ReviewLicenses.txt。
