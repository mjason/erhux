# ErhuX

ErhuX 是 macOS 和 iOS 的 Erhu 终端客户端。两个平台共用 `erhu/2` 连接层，分别用 AppKit 和 UIKit 的 SwiftTerm 视图渲染终端。

## 构建

用 Xcode 26 或更新版本打开 `ErhuX.xcodeproj`，选择 `ErhuX-macOS` 或 `ErhuX-iOS` scheme。首次构建时，Xcode 会下载 SwiftTerm，并提示信任其 Swift Package 构建插件。使用 `project.yml` 修改工程配置后，运行 `xcodegen generate`。

部署目标为 macOS 14 和 iOS 17。Liquid Glass 用于 macOS 26 和 iOS 26 及更新版本。安装到 iPhone 或 iPad 真机时，需要在 Xcode 中为 iOS target 设置开发团队。

## 连接和切换

- 首次点击「连接 Erhu」，填写访问令牌并按需导入服务端提供的 `ca.pem`。预填地址是 `192.168.2.70:28473`。每台服务器可单独命名，令牌存入本机钥匙串。
- macOS 使用「文件 → 连接服务器」为所选服务器打开独立窗口。按 Command–N 可打开新窗口并选择服务器。
- iOS 从顶部「服务器」菜单切换连接。切换时分离原终端，服务端会话继续运行。iOS 连接局域网服务器时需允许本地网络访问。
- 「会话列表」列出服务器上正在运行的会话。iOS 终端工具栏提供 SPC（Ctrl-D）、Esc、Tab、Ctrl-C 和方向键。

SwiftTerm 在终端视图进入窗口后启用 Metal，状态标记显示实际渲染后端。终端保留 18 pt 字号、苹方中文回退和 Nerd Fonts 符号字体。macOS 的透明终端窗口以 GlassTerm 为设计参考。

## 文件和网页

在已连接的 Erhu 窗格执行以下命令。文件和预览需要 macOS 26 或 iOS 26 及更新版本。

- `erhu-get ./dist` 在本机选择保存目录，下载文件或目录。
- `erhu-put ./assets` 在本机选择要上传的文件或目录。
- `erhu-wv ./dist/index.html &` 用内嵌浏览器打开远端网页。浏览器通过仅绑定本机回环地址的 HTTP 入口加载，页面资源通过已认证的 `erhu/2` QUIC 连接获取，预览使用临时 WebKit 会话，关闭时清理。

同一会话有多个客户端时，用服务器菜单的「复制客户端名称」取得名称，再给远端命令加上 `--to 客户端名称`。
