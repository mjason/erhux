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
        func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
            for try await _ in audio {}
            await update("改成明天")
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
