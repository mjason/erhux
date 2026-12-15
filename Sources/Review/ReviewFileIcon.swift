import CoreText
import SwiftUI

/// File-type colors stay independent of the Git status on the filename.
struct ReviewFileIcon: View {
    let glyph: String
    private let tint: Color

    private init(_ glyph: String, _ tint: Color) {
        self.glyph = glyph
        self.tint = tint
    }

    static func folder(expanded: Bool) -> Self {
        Self(expanded ? "cod-folder_opened" : "cod-folder", expanded ? ReviewMetrics.accent : WorkspaceTheme.secondary)
    }

    static func file(_ name: String) -> Self {
        let lower = name.lowercased()
        switch lower {
        case ".gitignore", ".gitattributes", ".gitmodules": return Self("dev-git", .orange)
        case "dockerfile", "compose.yaml", "compose.yml", "docker-compose.yml": return Self("dev-docker", .cyan)
        case "makefile", "cmakelists.txt": return Self("seti-makefile", .orange)
        case "license", "license.md", "license.txt": return Self("seti-license", .yellow)
        case "package.json", "package-lock.json": return Self("dev-npm", .red)
        case "tsconfig.json": return Self("seti-tsconfig", .cyan)
        case ".env", ".editorconfig": return Self("seti-config", WorkspaceTheme.secondary)
        default: break
        }
        switch (lower as NSString).pathExtension {
        case "jsx": return Self("dev-react", .cyan)
        case "vue": return Self("seti-vue", .mint)
        case "svelte": return Self("seti-svelte", .orange)
        case "ipynb": return Self("seti-notebook", .orange)
        case "png", "gif", "jpeg", "jpg", "webp", "heic", "bmp", "ico": return Self("seti-image", .purple)
        case "svg": return Self("seti-svg", .yellow)
        case "pdf": return Self("seti-pdf", .red)
        case "csv", "tsv": return Self("seti-csv", .green)
        case "db", "sqlite", "sqlite3": return Self("seti-db", .yellow)
        case "xml", "plist": return Self("seti-xml", .orange)
        case "ini", "conf", "cfg": return Self("seti-config", WorkspaceTheme.secondary)
        case "lock", "resolved": return Self("seti-lock", WorkspaceTheme.secondary)
        case "zip", "tar", "gz", "xz": return Self("cod-file_zip", .yellow)
        default: break
        }
        guard let language = ReviewLanguage.detect(file: name, text: "") else {
            return Self("cod-file", WorkspaceTheme.secondary)
        }
        return code(language)
    }

    static func code(_ language: ReviewLanguage) -> Self {
        switch language {
        case .gitignore: Self("dev-git", .orange)
        case .swift: Self("dev-swift", .orange)
        case .c: Self("custom-c", .cyan)
        case .cpp: Self("custom-cpp", .cyan)
        case .cuda: Self("seti-cu", .green)
        case .objc: Self("dev-apple", ReviewMetrics.accent)
        case .python: Self("dev-python", .yellow)
        case .ruby: Self("dev-ruby", Color(red: 1, green: 0.4, blue: 0.43))
        case .rust: Self("dev-rust", .orange)
        case .javascript: Self("seti-javascript", .yellow)
        case .typescript: Self("seti-typescript", .cyan)
        case .tsx: Self("dev-react", ReviewMetrics.accent)
        case .go: Self("seti-go2", .cyan)
        case .java: Self("dev-java", .orange)
        case .cSharp: Self("seti-c_sharp", .purple)
        case .php: Self("dev-php", ReviewMetrics.accent)
        case .html: Self("seti-html", .orange)
        case .css: Self("seti-css", .cyan)
        case .scala: Self("dev-scala", .red)
        case .lua: Self("dev-lua", ReviewMetrics.accent)
        case .bash: Self("cod-terminal", .mint)
        case .markdown: Self("cod-markdown", ReviewMetrics.accent)
        case .yaml: Self("dev-yaml", .pink)
        case .toml: Self("custom-toml", .orange)
        case .sql: Self("seti-db", .yellow)
        case .json: Self("cod-json", .yellow)
        }
    }

    // Normalize the visible outline once per glyph, ignoring the terminal font's line box.
    private static var outlines = [String: Path]()
    var outline: Path? {
        if let cached = Self.outlines[glyph] { return cached }
        let font = WorkspaceTheme.terminalIconFont(size: 100)
        let index = CTFontGetGlyphWithName(font, glyph as CFString)
        guard index != 0, let path = CTFontCreatePathForGlyph(font, index, nil) else { return nil }
        let bounds = path.boundingBoxOfPath
        let scale = 16 / max(bounds.width, bounds.height)
        let transform = CGAffineTransform(translationX: 8, y: 8)
            .scaledBy(x: scale, y: -scale)
            .translatedBy(x: -bounds.midX, y: -bounds.midY)
        let outline = Path(path).applying(transform)
        Self.outlines[glyph] = outline
        return outline
    }

    var body: some View {
        Group {
            if let outline {
                outline.fill(tint).frame(width: 16, height: 16)
            } else {
                Image(systemName: "doc.text").foregroundStyle(.secondary)
            }
        }
        .frame(width: 18, height: 18)
        .accessibilityHidden(true)
    }
}
