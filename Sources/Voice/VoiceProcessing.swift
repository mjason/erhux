import Foundation

// Apply only explicit aliases and confirmed corrections. Never feed one replacement
// back into another, or treat a partial match inside a path as a spoken term.
struct VoiceSpelling: Sendable {
    let text: String
    let applied: [String]

    init(_ source: String, rules: [VoiceTerm]) {
        let aliases = rules.filter { $0.heard != $0.word }
        guard !aliases.isEmpty, source.utf8.count <= 128 * 1024 else {
            text = source
            applied = []
            return
        }
        let table = Dictionary(aliases.map { ($0.id, $0.word) }, uniquingKeysWith: { first, _ in first })
        let pattern = table.keys.sorted { $0.count > $1.count }
            .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            text = source
            applied = []
            return
        }
        let literals = VoiceIntegrity.literals(in: source)
        var cursor = source.startIndex, output = "", used = [String]()
        var literalIndex = 0
        func identifier(_ c: Character) -> Bool { c.isASCII && (c.isLetter || c.isNumber || c == "_") }
        for hit in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(hit.range, in: source) else { continue }
            while literalIndex < literals.count, literals[literalIndex].upperBound <= range.lowerBound { literalIndex += 1 }
            if literalIndex < literals.count, literals[literalIndex].overlaps(range) { continue }
            let phrase = source[range]
            guard let first = phrase.first, let last = phrase.last,
                  let word = table[phrase.lowercased()], word != phrase else { continue }
            if identifier(first), range.lowerBound > source.startIndex,
               identifier(source[source.index(before: range.lowerBound)]) { continue }
            if identifier(last), range.upperBound < source.endIndex, identifier(source[range.upperBound]) { continue }
            output += source[cursor..<range.lowerBound] + word
            cursor = range.upperBound
            used.append(word)
        }
        text = output + source[cursor...]
        applied = used
    }
}

// Automatic cleanup has a narrower contract than an explicit edit, translation or question.
enum VoiceIntegrity {
    static func literals(in text: String) -> [Range<String.Index>] {
        guard text.contains(where: { "`/.-$".contains($0) }) else { return [] }
        let pattern = #/`[^`\n]+`|(?:[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/|(?:~|\.{1,2})?\/)[^\s，。！？、；：,;!?()`]+|(?:[a-zA-Z0-9_.-]+\/)+[a-zA-Z0-9_.-]+|--?[a-zA-Z][a-zA-Z0-9_-]*(?:=[a-zA-Z0-9_.-]+)?|[a-zA-Z_][a-zA-Z0-9_-]*\.[a-zA-Z][a-zA-Z0-9_.-]*|\$[A-Za-z_][A-Za-z_0-9]*/#
        return text.matches(of: pattern).map(\.range)
    }

    static func numbers(_ text: String) -> [String] {
        text.matches(of: #/[0-9]+(?:\.[0-9]+)*/#).map { String($0.output) }
    }

    static func negatives(_ text: String) -> Int {
        let phrases = text.replacing(#/识别|区别|分别|特别|个别|类别|级别|性别|离别|告别/#, with: "词")
        return phrases.matches(of: #/(?i)不要|不许|禁止|不得|无需|不用|不必|不能|没有|别|没|不|勿|莫|(?:^|[^a-z])(?:not|never|no|without|skip|avoid|[a-z]+n['’]t)(?![a-z])/#).count
    }

    private static func deniedActions(_ text: String) -> [String] {
        let clause = #/(?i)(?:不要|禁止|不得|无需|不用|不必|不能|别|不|勿|never |not |no |avoid |skip |n['’]t )[^，。！？,;.!?\n]{0,12}?(发布|上线|部署|删除|提交|推送|合并|重启|运行|执行|测试|publish|release|deploy|delete|commit|push|merge|restart|run|test)/#
        return text.matches(of: clause).map { $0.1.lowercased() }.sorted()
    }

    private static func dates(_ text: String) -> [String] {
        text.matches(of: #/(?i)(?:上|本|下|这)(?:周|星期|个月)|[前昨今明后]天|[去今明]年|today|tomorrow|yesterday/#)
            .map { $0.output.lowercased() }
    }

    static func plausibleTerm(_ pair: VoiceTerm) -> Bool {
        guard numbers(pair.heard) == numbers(pair.word), dates(pair.heard) == dates(pair.word),
              negatives(pair.heard) == 0, negatives(pair.word) == 0 else { return false }
        let latin = [pair.heard, pair.word].allSatisfy { $0.allSatisfy(\.isASCII) }
        if latin {
            let a = pair.heard.lowercased().filter { $0.isLetter || $0.isNumber }
            let b = pair.word.lowercased().filter { $0.isLetter || $0.isNumber }
            return VoiceVocabulary.close(a, b, max(1, min(3, max(a.count, b.count) / 3)))
        }
        if pair.heard.contains(#/\p{Han}/#), pair.word.contains(#/\p{Han}/#) {
            return localCorrection(pair)
        }
        return true
    }

    // Only use sound-alike Chinese and very close Latin edits without an AI review.
    // Keep cross-script guesses for review instead of assuming any translation is a spelling fix.
    static func localCorrection(_ pair: VoiceTerm) -> Bool {
        if pair.heard.allSatisfy(\.isASCII), pair.word.allSatisfy(\.isASCII) {
            return VoiceTerm.correction(from: pair.heard, to: pair.word) == pair
        }
        guard pair.heard.contains(#/\p{Han}/#), pair.word.contains(#/\p{Han}/#) else { return false }
        func sound(_ text: String) -> String? {
            text.applyingTransform(.mandarinToLatin, reverse: false)?
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
                .filter { !$0.isWhitespace }
        }
        guard let lhs = sound(pair.heard), !lhs.isEmpty else { return false }
        return lhs == sound(pair.word)
    }

    // A narrow spoken correction may supersede the immediately preceding value.
    // "不要发布" and "不要改" must never be classified as hesitation markers.
    static func resolved(_ input: String) -> String {
        let repair = #/(?i)[0-9]+(?:\.[0-9]+)*[\s,，。]*(?:不对|说错了|我是说|sorry|i mean)[\s,，。]*(?:改(?:成|为)|应该是|是)?\s*(?=[0-9])/#
        return input.replacing(repair, with: "")
    }

    static func accepts(_ candidate: String, for spelling: VoiceSpelling) -> Bool {
        let source = spelling.text
        let output = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if source == output { return true }
        guard !output.isEmpty, output.count <= max(source.count * 3, source.count + 48),
              !output.contains("```") || source.contains("```"),
              !output.contains(#/(?i)^\s*(?:<tool_call|\{\s*"(?:tool|function|arguments)"|当然可以|好的[，,！!]|我(?:已经|已|将为你)|以下是|sure[,!]|here(?:'s| is)|i have )/#)
                || source.contains(#/(?i)^(?:当然可以|好的|我已|我将|以下是|sure|here|i have)/#)
        else { return false }
        let expected = resolved(source)
        func protected(_ value: String) -> [String] { literals(in: value).map { String(value[$0]) } }
        guard protected(expected) == protected(output), negatives(expected) == negatives(output),
              dates(expected) == dates(output), deniedActions(expected) == deniedActions(output),
              numbers(expected) == numbers(output),
              spelling.applied.allSatisfy({ output.contains($0) }) else { return false }
        if source.contains(#/\p{Han}{3}/#), !output.contains(#/\p{Han}/#) { return false }
        return true
    }
}
