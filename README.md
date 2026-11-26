# ErhuX

ErhuX 是 macOS 和 iOS 的 Erhu 终端客户端。两个平台共用 `erhu/2` 连接层，分别用 AppKit 和 UIKit 的 SwiftTerm 视图渲染终端。

## 构建

用 Xcode 26 或更新版本打开 `ErhuX.xcodeproj`，选择 `ErhuX-macOS` 或 `ErhuX-iOS` scheme。首次构建时，Xcode 会下载 SwiftTerm，并提示信任其 Swift Package 构建插件。macOS target 另依赖 Sparkle。使用 `project.yml` 修改工程配置后，运行 `xcodegen generate`。

部署目标为 macOS 14 和 iOS 17。Liquid Glass 用于 macOS 26 和 iOS 26 及更新版本。安装到 iPhone 或 iPad 真机时，需要在 Xcode 中为 iOS target 设置开发团队。

## 发布 macOS 和自动更新

在 GitHub Releases 下载并安装首个正式 macOS 版本。ErhuX 会定期检查更新，也可以从「ErhuX → 检查更新…」手动检查。

每次发布前先把源代码推送到 `main`。发布机器需要 Xcode、已登录的 GitHub CLI、Apple Developer ID Application 签名权限，以及保存在登录钥匙串中、账户名为 `ErhuX` 的 Sparkle 签名密钥。换发布机器时，需要通过安全渠道迁移这把私钥。脚本默认使用 Xcode 已登录的 Apple 账户提交公证。也可以设置 `ERHUX_NOTARY_PROFILE`，使用由 `xcrun notarytool store-credentials` 创建的钥匙串凭据。

从 [Sparkle Releases](https://github.com/sparkle-project/Sparkle/releases/tag/2.10.1) 下载并解压 `Sparkle-2.10.1.tar.xz`，然后运行下列命令。第二个数字是构建号，每次发布必须递增。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export ERHUX_APPLE_TEAM=你的团队ID
export SPARKLE_TOOLS=/path/to/Sparkle/bin
./Scripts/release-macos.sh 0.1.0 1
```

脚本校验 Developer ID 签名和公证票据，发布兼容 Apple Silicon 与 Intel 的 ZIP，然后提交并推送 Sparkle 更新源。更新源仅在 GitHub Release 创建成功后更新。若发布成功但最后的 Git 推送失败，先处理分支差异，再推送脚本生成的更新源提交。

## 连接和切换

- 首次点击「连接 Erhu」，填写访问令牌并按需导入服务端提供的 `ca.pem`。预填地址是 `192.168.2.70:28473`。每台服务器可单独命名，令牌存入本机钥匙串。
- macOS 使用「文件 → 连接服务器」为所选服务器打开独立窗口。按 Command–N 可打开新窗口并选择服务器。
- iOS 从顶部「服务器」菜单切换连接。切换时分离原终端，服务端会话继续运行。iOS 连接局域网服务器时需允许本地网络访问。
- 「会话列表」列出服务器上正在运行的会话。iOS 终端工具栏提供 SPC（Ctrl-D）、Esc、Tab、Ctrl-C 和方向键。

macOS 连接 Erhu 0.1.1 或更新版本时，打开 SPC 菜单会临时切换到系统的 ASCII 输入源。退出菜单、终端失焦或断开连接时恢复原输入源。可在单台服务器的连接设置中关闭「SPC 自动切换输入法」。iOS 继续使用当前系统键盘。

SwiftTerm 在终端视图进入窗口后启用 Metal，状态标记显示实际渲染后端。终端保留 18 pt 字号、苹方中文回退和 Nerd Fonts 符号字体。macOS 的透明终端窗口以 GlassTerm 为设计参考。

## 文件和网页

在已连接的 Erhu 窗格执行以下命令。文件和预览需要 macOS 26 或 iOS 26 及更新版本。

- `erhu-get ./dist` 在本机选择保存目录，下载文件或目录。
- `erhu-put ./assets` 在本机选择要上传的文件或目录。
- `erhu-wv ./dist/index.html &` 用内嵌浏览器打开远端网页。浏览器通过仅绑定本机回环地址的 HTTP 入口加载，页面资源通过已认证的 `erhu/2` QUIC 连接获取，预览使用临时 WebKit 会话，关闭时清理。

同一会话有多个客户端时，用服务器菜单的「复制客户端名称」取得名称，再给远端命令加上 `--to 客户端名称`。
