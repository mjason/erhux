// swift-tools-version: 5.9
import PackageDescription

// Generated parser and header from shunsambongi/tree-sitter-gitignore
// f4685bf11ac466dd278449bcfe5fd014e94aa504, which has no Swift package.
let package = Package(
    name: "TreeSitterGitIgnore",
    products: [.library(name: "TreeSitterGitIgnore", targets: ["TreeSitterGitIgnore"])],
    targets: [
        .target(
            name: "TreeSitterGitIgnore", path: "Sources",
            cSettings: [.headerSearchPath(".")])
    ]
)
