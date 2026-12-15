import Foundation
import SwiftTreeSitter
import TreeSitterBash
import TreeSitterC
import TreeSitterCPP
import TreeSitterCSS
import TreeSitterCSharp
import TreeSitterCUDA
import TreeSitterGitIgnore
import TreeSitterGo
import TreeSitterHTML
import TreeSitterJSON
import TreeSitterJava
import TreeSitterJavaScript
import TreeSitterLua
import TreeSitterMarkdown
import TreeSitterObjc
import TreeSitterPHP
import TreeSitterPython
import TreeSitterRuby
import TreeSitterRust
import TreeSitterScala
import TreeSitterSql
import TreeSitterSwift
import TreeSitterTOML
import TreeSitterTSX
import TreeSitterTypeScript
import TreeSitterYAML

enum ReviewLanguage: CaseIterable, Sendable {
    case swift, c, cpp, cuda, objc, python, ruby, rust, javascript, typescript, tsx, go, java, cSharp, php, html,
        css, scala, lua, bash, markdown, yaml, toml, sql, json, gitignore

    static func detect(file: String, text: String) -> Self? {
        let name = (file as NSString).lastPathComponent
        if name.hasSuffix(".C") || name.hasSuffix(".H") { return .cpp }
        let suffix = name.split(separator: ".").last?.lowercased() ?? ""
        if let language = named(suffix) { return language }
        guard text.hasPrefix("#!") else { return nil }
        let command = text.prefix(160).prefix { !$0.isNewline }
        for word in command.split(whereSeparator: { $0 == "/" || $0.isWhitespace }).dropFirst() {
            let program = String(word.prefix { !$0.isNumber })
            if ["bash", "sh", "zsh", "ruby", "python", "node", "lua", "swift", "php"].contains(program) {
                return named(program)
            }
        }
        return nil
    }

    static func named(_ name: String) -> Self? {
        switch name.lowercased() {
        case "gitignore", "gitignore_global", "ignore": .gitignore
        case "swift": .swift
        case "c", "h": .c
        case "cpp", "cc", "c++", "hpp", "hh", "hxx", "h++", "ipp", "inl", "cxx", "tpp": .cpp
        case "cuda", "cu", "cuh": .cuda
        case "objective-c", "objc", "objectivec", "m", "mm": .objc
        case "python", "python3", "py", "pyw", "pyi", "pyx", "pxd": .python
        case "ruby", "rb", "rake", "gemspec", "rbw", "ru", "podspec", "gemfile", "rakefile", "podfile", "fastfile":
            .ruby
        case "rs", "rust": .rust
        case "js", "jsx", "mjs", "cjs", "javascript", "node": .javascript
        case "ts", "typescript", "mts", "cts": .typescript
        case "tsx": .tsx
        case "golang", "go": .go
        case "java": .java
        case "cs", "csharp", "c#", "csx": .cSharp
        case "php": .php
        case "html", "htm", "vue", "svelte": .html
        case "css": .css
        case "scala", "sc": .scala
        case "lua": .lua
        case "bash", "sh", "zsh", "bashrc", "zshrc", "bash_profile", "profile", "shell": .bash
        case "markdown", "md", "mdx": .markdown
        case "yaml", "yml": .yaml
        case "toml": .toml
        case "sql": .sql
        case "json", "jsonc", "geojson", "ipynb": .json
        default: nil
        }
    }

    private var grammar: (language: Language, module: String) {
        switch self {
        case .gitignore: (Language(tree_sitter_gitignore()), "TreeSitterGitIgnore")
        case .swift: (Language(tree_sitter_swift()), "TreeSitterSwift")
        case .c: (Language(tree_sitter_c()), "TreeSitterC")
        case .cpp: (Language(tree_sitter_cpp()), "TreeSitterCPP")
        case .cuda: (Language(tree_sitter_cuda()), "TreeSitterCUDA")
        case .objc: (Language(tree_sitter_objc()), "TreeSitterObjc")
        case .python: (Language(tree_sitter_python()), "TreeSitterPython")
        case .ruby: (Language(tree_sitter_ruby()), "TreeSitterRuby")
        case .rust: (Language(tree_sitter_rust()), "TreeSitterRust")
        case .javascript: (Language(tree_sitter_javascript()), "TreeSitterJavaScript")
        case .typescript: (Language(tree_sitter_typescript()), "TreeSitterTypeScript")
        case .tsx: (Language(tree_sitter_tsx()), "TreeSitterTSX")
        case .go: (Language(tree_sitter_go()), "TreeSitterGo")
        case .java: (Language(tree_sitter_java()), "TreeSitterJava")
        case .cSharp: (Language(tree_sitter_c_sharp()), "TreeSitterCSharp")
        case .php: (Language(tree_sitter_php()), "TreeSitterPHP")
        case .html: (Language(tree_sitter_html()), "TreeSitterHTML")
        case .css: (Language(tree_sitter_css()), "TreeSitterCSS")
        case .scala: (Language(tree_sitter_scala()), "TreeSitterScala")
        case .lua: (Language(tree_sitter_lua()), "TreeSitterLua")
        case .bash: (Language(tree_sitter_bash()), "TreeSitterBash")
        case .markdown: (Language(tree_sitter_markdown()), "TreeSitterMarkdown")
        case .yaml: (Language(tree_sitter_yaml()), "TreeSitterYAML")
        case .toml: (Language(tree_sitter_toml()), "TreeSitterTOML")
        case .sql: (Language(tree_sitter_sql()), "TreeSitterSql")
        case .json: (Language(tree_sitter_json()), "TreeSitterJSON")
        }
    }

    private var inherits: ReviewLanguage? {
        switch self {
        case .cuda: .cpp
        case .cpp, .objc: .c
        case .typescript, .tsx: .javascript
        default: nil
        }
    }

    private func querySource() throws -> String {
        let url: URL?
        if self == .gitignore {
            url = Bundle.main.url(forResource: "GitIgnoreReview", withExtension: "scm")
        } else if self == .swift {
            url = Bundle.main.url(forResource: "SwiftReview", withExtension: "scm")
        } else {
            let module = self == .tsx ? "TreeSitterTypeScript" : grammar.module
            let bundleName = module + "_" + module
            let bundle = Bundle.main.url(forResource: bundleName, withExtension: "bundle").flatMap(
                Bundle.init(url:))
            url = bundle?.url(forResource: "highlights", withExtension: "scm", subdirectory: "queries")
        }
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        var source = try String(contentsOf: url, encoding: .utf8)
        if let inherits { source = try inherits.querySource() + "\n" + source }
        if self == .cuda {
            source += """

                ["__shared__" "__constant__" "__restrict__" "__grid_constant__"] @keyword.modifier
                ["<<<" ">>>"] @keyword.launch
                ((identifier) @constant.builtin
                  (#match? @constant.builtin "^(threadIdx|blockIdx|blockDim|gridDim|warpSize)$"))
                """
        }
        return source
    }

    func configuration() throws -> LanguageConfiguration {
        let language = grammar.language
        let query = try Query(language: language, data: Data(querySource().utf8))
        return LanguageConfiguration(language, name: grammar.module, queries: [.highlights: query])
    }
}
