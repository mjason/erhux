import XCTest
@testable import ErhuX

@MainActor
final class VoiceLibraryTests: XCTestCase {
    private func isolated() throws -> VoiceLibrary {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return VoiceLibrary(defaults: defaults)
    }

    func testVocabularyAndProviderHints() async throws {
        let library = try isolated()
        let words = VoiceTerm.parse("  Johnny Beat => JohnnyBT\nErhuX\nErhuX\nsk-fake\n/path/private")
        XCTAssertEqual(words.map(\.word), ["JohnnyBT", "ErhuX"])
        library.saveWords(words, automatic: [])
        let project = VoiceVocabulary.projectWords(name: "Demo", files: ["VoiceInput.swift", ".env", "secret.json"],
                                                   source: "private func launchPanel() {}\nlet secret = \"hidden\"\nstruct Card {}")
        XCTAssertEqual(Set(project), ["Demo", "VoiceInput", "launchPanel", "Card"])
        XCTAssertFalse(library.vocabulary(project: project, mode: .coding).hotwords.contains("VoiceInput"))
        library.defaults.set(true, forKey: VoiceLibrary.contextKey)
        let vocabulary = library.vocabulary(project: project, mode: .coding)
        XCTAssertTrue(vocabulary.hints(for: "检查 boyce input 的方法").contains("boyce input => VoiceInput"))
        XCTAssertTrue(vocabulary.hints(for: "检查 voiceinbook.swift").contains("voiceinbook => VoiceInput"))
        XCTAssertEqual(vocabulary.hints(for: "打开 johnny beat"), ["Johnny Beat => JohnnyBT"])
        XCTAssertTrue(vocabulary.hints(for: "没有提到项目词").isEmpty)
        XCTAssertTrue(library.vocabulary(project: project, mode: .cleanup).hints(for: "voice input").isEmpty)
        XCTAssertEqual(vocabulary.hotwords.prefix(2), ["JohnnyBT", "ErhuX"])
        XCTAssertTrue(vocabulary.hotwords.contains("VoiceInput"))
        let frame = try DoubaoFrame.start(hotwords: vocabulary.hotwords)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.dropFirst(12)) as? [String: Any])
        let request = try XCTUnwrap(body["request"] as? [String: Any])
        let context = try XCTUnwrap((request["corpus"] as? [String: String])?["context"])
        let params = try JSONDecoder().decode([String: [[String: String]]].self, from: Data(context.utf8))
        XCTAssertTrue(params["hotwords"]?.contains(["word": "VoiceInput"]) == true)
        XCTAssertFalse(context.contains("hidden"))
        XCTAssertFalse(context.contains("Johnny Beat"))
    }

    func testCorrectionsAreOptInAndRequireTwoConfirmations() async throws {
        let library = try isolated()
        func learn() { library.learn(from: "打开 Johnny Beat 项目", to: "打开 JohnnyBT 项目") }
        learn()
        library.setLearning(true)
        learn()
        XCTAssertTrue(library.learned.isEmpty)
        learn()
        XCTAssertEqual(library.learned.map(\.line), ["Johnny Beat => JohnnyBT"])
        XCTAssertEqual(VoiceLibrary(defaults: library.defaults).learned, library.learned)
        XCTAssertNil(VoiceTerm.correction(from: "先别发布", to: "我改主意了，请直接发布。"))
        XCTAssertNil(VoiceTerm.correction(from: "请用 Rust", to: "请用 Swift"))
        XCTAssertNil(VoiceTerm.correction(from: "修复", to: "修复 sk-example"))
        XCTAssertEqual(VoiceTerm.correction(from: "userId", to: "userID")?.word, "userID")
    }

    func testHistoryIsBoundedAndLocal() async throws {
        let library = try isolated()
        library.record(raw: "unused", result: "unused")
        XCTAssertTrue(library.history.isEmpty)
        library.defaults.set(true, forKey: VoiceLibrary.historyKey)
        for i in 0..<24 { library.record(raw: "\(i)", result: "result \(i)") }
        XCTAssertEqual(library.history.count, 20)
        XCTAssertEqual(library.history.last?.raw, "4")
        library.delete(library.history[0])
        XCTAssertEqual(VoiceLibrary(defaults: library.defaults).history.first?.result, "result 22")
        library.delete()
        XCTAssertNil(library.defaults.data(forKey: "voice.history"))
    }

    struct Utterance: SpeechRecognitionProvider {
        var phrase = "改成明天"

        func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
            for try await _ in audio {}
            await update(phrase)
        }
    }

    private func finish(_ voice: VoiceInput, edit: Bool) async throws {
        let (stream, sink) = VoiceAudio.makeStream()
        voice.start(target: nil, provider: Utterance(), audio: stream, edit: edit)
        voice.release()
        sink.finish()
        try await wait(voice)
    }

    private func wait(_ voice: VoiceInput) async throws {
        for _ in 0..<100 {
            if !voice.busy { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Voice input did not finish")
    }

    func testVoiceEditOfSelectionUndoAndWholeDraft() async throws {
        let library = try isolated()
        library.defaults.set(true, forKey: VoiceLibrary.historyKey)
        let voice = VoiceInput(library: library, loadRefiner: { { _ in "明天" } })
        let before = "🐈今天合并，不发布"
        voice.recover(before, target: nil)
        voice.selection = (before as NSString).range(of: "今天")
        try await finish(voice, edit: true)
        XCTAssertEqual(voice.text, "🐈明天合并，不发布")
        XCTAssertEqual(voice.selection, NSRange(location: 2, length: 2))
        voice.useOriginal()
        XCTAssertEqual(voice.text, before)
        try await finish(voice, edit: true)
        XCTAssertEqual(voice.text, "明天")
        XCTAssertTrue(library.history.isEmpty)
        XCTAssertNil(voice.target)
    }

    func testRetrySendsOnlyLastDictationAndKeepsEditedPrefix() async throws {
        let library = try isolated()
        var offline = true
        let voice = VoiceInput(library: library, loadRefiner: {
            if offline { return { _ in throw URLError(.timedOut) } }
            return { input in
                XCTAssertEqual(input, "改成明天")
                return "改成明天。"
            }
        })
        voice.recover("敏感草稿", target: nil)
        try await finish(voice, edit: false)
        XCTAssertEqual(voice.retryText, "改成明天")
        offline = false
        voice.retryCleanup()
        try await wait(voice)
        XCTAssertEqual(voice.text, "敏感草稿改成明天。")
        XCTAssertNil(voice.retryText)
        voice.useOriginal()
        XCTAssertEqual(voice.text, "敏感草稿改成明天")
    }

    func testRawModeBypassesKeyAndSimpleText() async throws {
        let library = try isolated()
        XCTAssertEqual(DictationMode.current(library.defaults), .coding)
        library.defaults.set("raw", forKey: DictationMode.key)
        XCTAssertNil(try DeepSeekRefinement.configured(data: Data(), defaults: library.defaults))
        XCTAssertTrue(DictationMode.isSimple("继续"))
        XCTAssertFalse(DictationMode.isSimple("不要发布"))
    }
}

extension VoiceLibraryTests {
    private var context: VoiceContext {
        VoiceContext(server: "host:1234", directory: "/work/project/src", project: "/work/project")
    }

    func testMemoryExtractsOnlyManualChangesAndFiltersModelOutput() async throws {
        let sample = VoiceSample(raw: "把强尼比特的回测逻辑改一下", cleaned: "把 Johnny Bit 的回测逻辑改一下。",
                                 prefix: "private draft ", context: context, id: UUID())
        let pairs = sample.changes(final: "private draft 把 JohnnyBT 的回测逻辑改一下。")
        XCTAssertEqual(pairs.map(\.line), ["Johnny Bit => JohnnyBT", "强尼比特 => JohnnyBT"])
        XCTAssertEqual(VoiceSample.approved("[1,1]", from: pairs).map(\.heard), ["强尼比特"])
        XCTAssertTrue(VoiceSample.approved("[0,3]", from: pairs).isEmpty)
        XCTAssertTrue(VoiceSample.approved("[\"invented\"]", from: pairs).isEmpty)
        XCTAssertTrue(sample.changes(final: sample.prefix + sample.cleaned).isEmpty)
        XCTAssertTrue(sample.changes(final: "different prefix JohnnyBT").isEmpty)
        XCTAssertTrue(sample.changes(final: "private draft 把 sk-example 的回测逻辑改一下。").isEmpty)
        let multi = VoiceSample(raw: "把可得克斯和速推修复", cleaned: "把 Code X 和 Swift UI 修复。",
                                prefix: "", context: context, id: UUID())
        XCTAssertEqual(multi.changes(final: "把 Codex 和 SwiftUI 修复。").map(\.line),
                       ["Code X => Codex", "Swift UI => SwiftUI", "可得克斯 => Codex", "速推 => SwiftUI"])
    }

    func testScopedLearningCandidateAndConfirmation() async throws {
        let library = try isolated()
        library.setLearning(true, ai: true)
        for n in 1...2 {
            let sample = VoiceSample(raw: "请打开强尼比特", cleaned: "请打开 Johnny Beat", prefix: "private draft ",
                                     context: context, id: UUID())
            library.confirm(sample, final: "private draft 请打开 JohnnyBT") { payload in
                XCTAssertFalse(payload.contains("private"))
                XCTAssertFalse(payload.contains("打开"))
                XCTAssertFalse(payload.contains("/work"))
                return "[0,1]"
            }
            for _ in 0..<100 {
                if library.memories.first?.confirmations == n { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(library.memories.count, 2)
            let words = library.vocabulary(project: [], mode: .coding, context: context)
            XCTAssertTrue(words.hints(for: "强尼比特").contains("强尼比特 => JohnnyBT"))
            XCTAssertEqual(words.hotwords.contains("JohnnyBT"), n == 2)
        }
        let restored = VoiceLibrary(defaults: library.defaults)
        XCTAssertEqual(restored.memories, library.memories)
        let sibling = VoiceContext(server: context.server, directory: "/work/project/other", project: context.project)
        let foreign = VoiceContext(server: "different", directory: context.directory, project: context.project)
        XCTAssertTrue(restored.vocabulary(project: [], mode: .coding, context: sibling).hotwords.contains("JohnnyBT"))
        XCTAssertFalse(restored.vocabulary(project: [], mode: .coding, context: foreign).hotwords.contains("JohnnyBT"))
        XCTAssertFalse(restored.vocabulary(project: [], mode: .coding).hotwords.contains("JohnnyBT"))
        XCTAssertTrue(restored.history.isEmpty)
    }

    func testFolderOverrideAndRevokingLearning() async throws {
        let library = try isolated()
        let original = VoiceTerm(heard: "专有名词", word: "ProjectName")
        let local = VoiceTerm(heard: "专有名词", word: "FolderName")
        library.setLearning(true)
        library.remember([original], in: context)
        library.manage(try XCTUnwrap(library.memories.first), confirm: true)
        library.defaults.set(true, forKey: VoiceLibrary.folderKey)
        library.remember([local], in: context)
        library.remember([local], in: context)
        let words = library.vocabulary(project: [], mode: .coding, context: context)
        XCTAssertEqual(words.hints(for: original.heard), [local.line])
        library.manage(try XCTUnwrap(library.memories.first), confirm: false)
        XCTAssertEqual(library.vocabulary(project: [], mode: .coding, context: context).hints(for: original.heard), [original.line])
        let root = VoiceContext(server: context.server, directory: "/work/project", project: context.project)
        library.remember([local], in: root)
        XCTAssertEqual(library.memories.first?.priority(in: context), 0)
        library.remember([local], in: context)
        library.setLearning(false)
        XCTAssertEqual(library.memories.map(\.term), [original])
        XCTAssertFalse(library.vocabulary(project: [], mode: .coding, context: context).hotwords.contains(original.word))
        XCTAssertNil(VoiceContext(server: "h", directory: "/work/project2", project: "/work/project").root)
    }

    func testSnippetExpansionIsLocalAndReversible() async throws {
        let library = try isolated()
        library.defaults.set("改成明天 => git diff --stat", forKey: VoiceLibrary.snippetKey)
        library.defaults.set(true, forKey: VoiceLibrary.historyKey)
        let voice = VoiceInput(library: library, loadRefiner: { XCTFail("Unexpected cloud request"); return nil })
        voice.tryVoice()
        try await finish(voice, edit: false)
        XCTAssertEqual(voice.text, "git diff --stat")
        XCTAssertTrue(library.history.isEmpty)
        XCTAssertNil(VoiceSnippet.expand("先改成明天", in: library.snippets))
        voice.useOriginal()
        XCTAssertEqual(voice.text, "改成明天")
    }

    func testToolInstructionsAreIndependentAndFallBackToDefaults() async throws {
        let library = try isolated()
        let defaults = library.defaults
        defaults.set(["prompt": "Preserve my issue template.", "polish": "   "], forKey: VoiceTransform.promptsKey)
        XCTAssertEqual(VoiceTransform.prompt.instruction(in: defaults), "Preserve my issue template.")
        XCTAssertEqual(VoiceTransform.polish.instruction(in: defaults), VoiceTransform.polish.prompt)
        XCTAssertEqual(VoiceTransform.english.instruction(in: defaults), VoiceTransform.english.prompt)
        XCTAssertNil(defaults.string(forKey: DeepSeekRefinement.promptKey))
    }

    func testToolsTransformOnlySelectionAndUndo() async throws {
        let library = try isolated()
        let voice = VoiceInput(library: library, loadRefiner: { { input in
            XCTAssertEqual(input, "只改这里")
            return "Only here"
        } })
        let draft = "👩‍💻只改这里，保留后文"
        voice.recover(draft, target: nil)
        voice.selection = (draft as NSString).range(of: "只改这里")
        voice.apply(.english)
        try await wait(voice)
        XCTAssertEqual(voice.text, "👩‍💻Only here，保留后文")
        voice.useOriginal()
        XCTAssertEqual(voice.text, draft)
    }
}

extension VoiceLibraryTests {
    func testOverlappingCleanupPreservesOrderAndFailedSegment() async throws {
        let library = try isolated()
        library.defaults.set(true, forKey: VoiceLibrary.historyKey)
        let voice = VoiceInput(library: library, loadRefiner: { { input in
            switch input {
            case "第一段":
                try await Task.sleep(for: .milliseconds(100))
                return "第一段。"
            case "第二段": throw URLError(.timedOut)
            case "第三段": return "第三段。"
            default: XCTFail("Unexpected segment"); return input
            }
        } })
        voice.recover("已有草稿", target: nil)
        for phrase in ["第一段", "第二段", "第三段"] {
            let (audio, sink) = VoiceAudio.makeStream()
            voice.start(target: nil, provider: Utterance(phrase: phrase), audio: audio)
            voice.release()
            sink.finish()
            for _ in 0..<100 where voice.phase == .finishing { try await Task.sleep(for: .milliseconds(1)) }
            if phrase != "第三段" { XCTAssertTrue(voice.canAppend) }
        }
        try await wait(voice)
        XCTAssertEqual(voice.text, "已有草稿第一段。第二段第三段。")
        XCTAssertEqual(library.history.map(\.raw), ["第一段第二段第三段"])
        XCTAssertNotNil(voice.message)
        XCTAssertNil(voice.retryText)
        voice.useOriginal()
        XCTAssertEqual(voice.text, "已有草稿第一段第二段第三段")
    }

    func testLocalLearningFollowsOriginalTabAndRawModeNeverCallsJudge() async throws {
        let library = try isolated()
        library.setLearning(true, ai: true)
        library.defaults.set(DictationMode.raw.rawValue, forKey: DictationMode.key)
        let voice = VoiceInput(library: library, loadRefiner: { nil })
        let target = VoiceTarget(connection: UUID(), session: "example", epoch: 1, tab: 3)
        voice.context = context
        let (audio, sink) = VoiceAudio.makeStream()
        voice.start(target: target, provider: Utterance(phrase: "请打开 Johnny Beat 项目"), audio: audio)
        voice.context = VoiceContext(server: "other", directory: "/elsewhere")
        voice.release()
        sink.finish()
        try await wait(voice)
        voice.text = "请打开 JohnnyBT 项目"
        voice.confirmEdits()
        let sample = VoiceSample(raw: "打开 Swift UI", cleaned: "打开 Swift UI", prefix: "", context: context, id: UUID())
        library.confirm(sample, final: "打开 SwiftUI") { _ in XCTFail("Unexpected request"); return "[]" }
        for _ in 0..<100 where library.memories.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(Set(library.memories.map(\.term.word)), ["JohnnyBT", "SwiftUI"])
        XCTAssertTrue(library.memories.allSatisfy { $0.server == context.server && $0.path == context.project })
    }

    func testDisablingLearningDiscardsLateAIReply() async throws {
        let library = try isolated()
        library.setLearning(true, ai: true)
        let sample = VoiceSample(raw: "打开 Swift UI", cleaned: "打开 Swift UI", prefix: "", context: context, id: UUID())
        let (events, sender) = AsyncStream<Void>.makeStream()
        library.confirm(sample, final: "打开 SwiftUI") { _ in
            sender.yield()
            try? await Task.sleep(for: .seconds(1))
            return "[0]"
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(1))
            sender.finish()
        }
        var listener = events.makeAsyncIterator()
        let requested = await listener.next() != nil
        timeout.cancel()
        XCTAssertTrue(requested)
        library.setLearning(false)
        library.setLearning(true, ai: true)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(library.memories.isEmpty)
    }
}

extension VoiceLibraryTests {
    func testNoLearningForChangedRequestOrTime() async throws {
        func changes(_ a: String, _ b: String) -> [VoiceTerm] {
            VoiceSample(raw: a, cleaned: a, prefix: "", context: context, id: UUID()).changes(final: b)
        }
        for (a, b) in [("本周发布", "下周发布"), ("检查 /tmp/file", "检查 /tmp/files"), ("改成 Rust", "改成 Swift"),
                       ("改成 30 天", "改成 60 天"), ("不要提交", "现在提交"),
                       ("先写文档", "先删文档"), ("切换 node18", "切换 node22")] {
            XCTAssertTrue(changes(a, b).isEmpty, a)
        }
        let pair = try XCTUnwrap(changes("请启动回侧", "请启动回测").first)
        XCTAssertEqual(pair.line, "回侧 => 回测")
        XCTAssertTrue(VoiceIntegrity.localCorrection(pair))
    }

    func testLocalAliasesRespectBoundariesAndNeverCascade() async throws {
        let rules = VoiceTerm.parse("强尼 => Johnny\n强尼比特 => JohnnyBT\nJohnnyBT => DoNotCascade\n缓存 => 本机缓存\ncodeX => Codex")
        let words = VoiceVocabulary(personal: rules)
        let text = "强尼比特 用 codeX 和 MyCodeX 改 /tmp/codeX、codeX.swift、`codeX` 和 --codeX 缓存"
        let corrected = words.spelling(for: text, mode: .coding)
        XCTAssertEqual(corrected.text, "JohnnyBT 用 Codex 和 MyCodeX 改 /tmp/codeX、codeX.swift、`codeX` 和 --codeX 本机缓存")
        XCTAssertEqual(words.spelling(for: text, mode: .raw).text, text)
        XCTAssertEqual(VoiceVocabulary(tentative: rules).spelling(for: text, mode: .coding).text, text)
    }

    func testCleanupIntegrityAndExplicitNumericRepair() async throws {
        func accepts(_ source: String, _ output: String) -> Bool {
            VoiceIntegrity.accepts(output, for: VoiceSpelling(source, rules: []))
        }
        XCTAssertTrue(accepts("嗯端口改成 8000，不对，改成 9000，别发布", "端口改成 9000，不要发布。"))
        XCTAssertFalse(accepts("端口改成 8000，不对，改成 9000", "端口改成 8000"))
        XCTAssertFalse(accepts("不要发布", "发布"))
        XCTAssertFalse(accepts("不要发布，先测试", "先发布，不要测试"))
        XCTAssertFalse(accepts("检查 /tmp/main.rb", "检查 /tmp/test.rb"))
        XCTAssertFalse(accepts("git log --oneline", "git log --all"))
        XCTAssertFalse(accepts("检查构建", "我已经检查了构建。"))
        XCTAssertFalse(accepts("只看代码", "请检查 3 个文件"))
        XCTAssertFalse(accepts("请先写测试", "Write tests."))
        XCTAssertTrue(accepts("帮我那个修复语音识别", "帮我修复语音识别。"))
    }

    func testConfirmedCorrectionBeforeCleanupAndUnsafeOutputFallsBack() async throws {
        let library = try isolated()
        library.setLearning(true)
        let entry = VoiceTerm(heard: "强尼比特", word: "JohnnyBT")
        library.remember([entry], in: context)
        library.remember([entry], in: context)
        let voice = VoiceInput(library: library, loadRefiner: { { input in
            XCTAssertEqual(input, "先检查 JohnnyBT 不要发布")
            return "检查 JohnnyBT 后发布"
        } })
        voice.context = context
        let (audio, sink) = VoiceAudio.makeStream()
        let target = VoiceTarget(connection: UUID(), session: "test", epoch: 1, tab: 2)
        voice.start(target: target, provider: Utterance(phrase: "先检查 强尼比特 不要发布"), audio: audio)
        voice.release()
        sink.finish()
        try await wait(voice)
        XCTAssertFalse(voice.refined)
        XCTAssertEqual(voice.message, DeepSeekRefinement.Failure.changedMeaning.localizedDescription)
        XCTAssertEqual(voice.text, "先检查 JohnnyBT 不要发布")
        voice.useOriginal()
        XCTAssertEqual(voice.text, "先检查 强尼比特 不要发布")
    }

    func testDoubaoUtterancesAndBlankFinal() async throws {
        func decode(_ json: String, flags: UInt8) throws -> DoubaoFrame.Response {
            let data = Data(json.utf8)
            return try DoubaoFrame.decode(Data([17, flags, 16, 0, 0, 0, 0, UInt8(data.count)]) + data)
        }
        let sentence = try decode(#"{"result":[{"utterances":[{"definite":true,"text":"第一句。"},{"text":"第二句"}]}]}"#, flags: 0x90)
        XCTAssertFalse(sentence.last)
        XCTAssertEqual(sentence.text, "第一句。第二句")
        let blank = try decode(#"{"result":{"text":" "}}"#, flags: 0x92)
        XCTAssertTrue(blank.last)
        XCTAssertNil(blank.text)
    }
}

extension VoiceLibraryTests {
    func testManualCorrectionBeforeSupplementOnlyLearnsOnConfirmation() async throws {
        let library = try isolated()
        library.setLearning(true)
        let voice = VoiceInput(library: library, loadRefiner: { nil })
        voice.context = context
        let target = VoiceTarget(connection: UUID(), session: "test", epoch: 1, tab: 2)
        let (audio, sink) = VoiceAudio.makeStream()
        voice.start(target: target, provider: Utterance(phrase: "请启动回侧"), audio: audio)
        voice.release()
        sink.finish()
        try await wait(voice)
        voice.text = "请启动回测"
        try await finish(voice, edit: false)
        XCTAssertTrue(library.memories.isEmpty)
        voice.confirmEdits()
        for _ in 0..<100 where library.memories.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(library.memories.map(\.term.line), ["回侧 => 回测"])
    }
}

extension VoiceLibraryTests {
    func testOfflineSpellingRequiresNoCloudAndRawBypassesReplacements() async throws {
        let library = try isolated()
        library.saveWords(VoiceTerm.parse("改成明天 => 改成 MingTian"), automatic: [])
        for mode in [DictationMode.raw, .coding] {
            library.defaults.set(mode.rawValue, forKey: DictationMode.key)
            let voice = VoiceInput(library: library, loadRefiner: { nil })
            voice.tryVoice()
            try await finish(voice, edit: false)
            XCTAssertEqual(voice.text, mode == .raw ? "改成明天" : "改成 MingTian")
            XCTAssertFalse(voice.refined)
            voice.useOriginal()
            XCTAssertEqual(voice.text, "改成明天")
        }
    }
}
