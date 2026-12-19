import AppKit
import AVFoundation
import IOKit.hidsystem
import XCTest
@testable import ErhuX

final class VoiceTests: XCTestCase {
    @MainActor func testShortcutTracksOnlySelectedSideUntilRelease() throws {
        func change(_ key: VoiceModifier, _ flags: NSEvent.ModifierFlags, _ sides: Int32 = 0) throws -> NSEvent {
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true))
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: UInt64(flags.rawValue) | UInt64(sides))
            return try XCTUnwrap(NSEvent(cgEvent: event))
        }
        let pairs: [(VoiceModifier, VoiceModifier, NSEvent.ModifierFlags, Int32, Int32)] = [
            (.leftShift, .rightShift, .shift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK),
            (.leftOption, .rightOption, .option, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK),
            (.leftCommand, .rightCommand, .command, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK)
        ]
        for (left, right, flag, l, r) in pairs {
            for (key, other, bit, opposite) in [(left, right, l, r), (right, left, r, l)] {
                let data = try JSONEncoder().encode(VoiceShortcut(modifier: key))
                let shortcut = try JSONDecoder().decode(VoiceShortcut.self, from: data)
                XCTAssertEqual(shortcut.modifier, key)
                XCTAssertTrue(try shortcut.matches(change(key, flag, bit)))
                XCTAssertFalse(try shortcut.matches(change(other, flag, opposite)))
                XCTAssertFalse(try shortcut.released(change(other, flag, bit | opposite)))
                XCTAssertTrue(try shortcut.released(change(key, flag, opposite)))
                XCTAssertFalse(try shortcut.matches(change(key, flag, opposite)))
                XCTAssertTrue(try shortcut.matches(change(key, flag)))
                XCTAssertTrue(try shortcut.released(change(key, [])))
            }
        }
    }

    @MainActor func testLegacyShortcutPreservesCombinationAndLocalizesSpace() throws {
        let json = Data(#"{"code":49,"modifiers":262144,"label":"⌃空格"}"#.utf8)
        let shortcut = try JSONDecoder().decode(VoiceShortcut.self, from: json)
        XCTAssertNil(shortcut.modifier)
        XCTAssertEqual(shortcut.label, "⌃" + String(localized: "Space"))
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
                isARepeat: false, keyCode: shortcut.code))
        }
        XCTAssertTrue(try shortcut.matches(event(.keyDown, .control)))
        XCTAssertFalse(try shortcut.matches(event(.keyDown, [.control, .shift])))
        XCTAssertTrue(try shortcut.released(event(.keyUp, [])))
    }

    func testRequestAndAudioPacketBoundaries() throws {
        let service = DoubaoASR(apiKey: "fixture", resourceID: "volc.seedasr.sauc.duration")
        XCTAssertEqual(service.request.value(forHTTPHeaderField: "X-Api-Key"), "fixture")
        XCTAssertNotEqual(service.request.value(forHTTPHeaderField: "X-Api-Request-Id"),
                          service.request.value(forHTTPHeaderField: "X-Api-Request-Id"))
        let first = try DoubaoFrame.start()
        XCTAssertEqual(Array(first.prefix(8)), [17, 17, 16, 0, 0, 0, 0, 1])
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: first.dropFirst(12)) as? [String: Any])
        let request = try XCTUnwrap(payload["request"] as? [String: Any])
        XCTAssertEqual(request["enable_nonstream"] as? Bool, false)
        XCTAssertEqual(request["result_type"] as? String, "full")
        var packets = DoubaoFrame.Packets()
        XCTAssertThrowsError(try packets.finish())
        XCTAssertTrue(packets.append(Data(repeating: 0, count: 6400)).isEmpty)
        let frames = packets.append(Data(repeating: 1, count: 6402))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(Array(frames[0].prefix(12)), [17, 33, 0, 0, 0, 0, 0, 2, 0, 0, 25, 0])
        XCTAssertEqual(Array(try packets.finish()), [17, 35, 0, 0, 255, 255, 255, 252, 0, 0, 0, 2, 1, 1])
    }

    func testResponseIgnoresSentenceEndAndHonorsFinalFlag() throws {
        let json = Data(#"{"result":{"text":"第一句","utterances":[{"definite":true}]}}"#.utf8)
        let response = Data([17, 145, 16, 0, 0, 0, 0, 1, 0, 0, 0, UInt8(json.count)]) + json
        let partial = try DoubaoFrame.decode(response)
        XCTAssertFalse(partial.last)
        XCTAssertEqual(partial.text, "第一句")
        for end in 0..<response.count {
            XCTAssertThrowsError(try DoubaoFrame.decode(response.prefix(end)))
        }
        let compressed = try XCTUnwrap(Data(base64Encoded: "H4sIAGlaIWsC/6tWKkotLs0pUbKqVipJrQDSSs93dzxfsV+pthYASMGt5RwAAAA="))
        let final = try DoubaoFrame.decode(Data([17, 147, 17, 0, 255, 255, 255, 254, 0, 0, 0, UInt8(compressed.count)]) + compressed)
        XCTAssertTrue(final.last)
        XCTAssertEqual(final.text, "终稿")
        XCTAssertThrowsError(try DoubaoFrame.decode(Data([17, 240, 0, 0, 0, 0, 0, 7]))) {
            guard case VoiceError.rejected(7) = $0 else { return XCTFail("Expected service error") }
        }
    }

    private struct Example: SpeechRecognitionProvider {
        func transcribe(_ audio: VoiceAudio, update: @escaping @Sendable (String) async -> Void) async throws {
            for try await data in audio { await update(String(decoding: data, as: UTF8.self)) }
            await update("最终结果")
        }
    }

    @MainActor private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("State did not settle")
    }

    @MainActor func testManualStopEditingMinimizeAndSafeInsertion() async throws {
        let voice = VoiceInput(loadRefiner: { nil })
        let target = VoiceTarget(connection: UUID(), session: "main", epoch: 1, tab: 3)
        let (stream, sink) = VoiceAudio.makeStream()
        voice.start(target: target, provider: Example(), audio: stream)
        sink.yield(Data("第一句".utf8))
        sink.yield(Data("第一句 第二句".utf8))
        try await waitFor { voice.text == "第一句 第二句" }
        XCTAssertEqual(voice.phase, .recording)
        voice.release()
        XCTAssertFalse(voice.canInsert(into: target))
        XCTAssertEqual(voice.phase, .finishing)
        sink.finish()
        try await waitFor { voice.phase == .editing }
        XCTAssertEqual(voice.text, "最终结果")
        voice.text = "修复 🐛\r\npath\t\u{1b}\u{0}a\u{2028}b"
        voice.selection = NSRange(location: 3, length: 2)
        voice.minimize()
        XCTAssertFalse(voice.canInsert(into: target))
        voice.restore()
        XCTAssertEqual(voice.selection, NSRange(location: 3, length: 2))
        XCTAssertEqual(voice.insertion, "修复 🐛  path a b")
        XCTAssertTrue(voice.canInsert(into: target))
        XCTAssertFalse(voice.canInsert(into: nil))
        XCTAssertFalse(voice.canInsert(into: .init(connection: target.connection, session: "main", epoch: 1, tab: 4)))
        XCTAssertFalse(voice.canInsert(into: .init(connection: UUID(), session: "main", epoch: 1, tab: 3)))
        let draft = voice.text
        let (second, more) = VoiceAudio.makeStream()
        voice.start(target: nil, provider: Example(), audio: second)
        more.yield(Data("追加".utf8))
        try await waitFor { voice.text == draft + "追加" }
        voice.cancelHold()
        more.finish()
        XCTAssertEqual(voice.text, draft)
        XCTAssertEqual(voice.phase, .editing)
        let (third, last) = VoiceAudio.makeStream()
        voice.start(target: nil, provider: Example(), audio: third)
        last.yield(Data("保留".utf8))
        try await waitFor { voice.text == draft + "保留" }
        last.finish(throwing: VoiceError.interrupted)
        try await waitFor { voice.phase == .editing }
        XCTAssertEqual(voice.text, draft + "保留")
        XCTAssertNotNil(voice.message)
        voice.discard()
        XCTAssertNil(voice.target)
        XCTAssertEqual(voice.text, "")
    }

    @MainActor func testInsertAndReturnSubmitsOnlyAfterTheEditedPaste() async throws {
        let target = VoiceTarget(connection: UUID(), session: "main", epoch: 1, tab: 3)
        let other = VoiceTarget(connection: target.connection, session: "main", epoch: 1, tab: 4)
        for bracketed in [false, true] {
            for submit in [false, true] {
                let voice = VoiceInput(loadRefiner: { nil })
                let (stream, sink) = VoiceAudio.makeStream()
                var batches = [String]()
                func insert(_ current: VoiceTarget?) {
                    voice.insert(into: current, bracketed: bracketed, submit: submit) {
                        batches.append(String(decoding: $0, as: UTF8.self))
                    }
                }
                voice.start(target: target, provider: Example(), audio: stream)
                voice.release()
                insert(target)
                sink.finish()
                try await waitFor { voice.phase == .editing }
                voice.text = "\n\t"
                insert(target)
                voice.text = "检查\n文件\t🐛\u{1b}\r"
                insert(nil)
                insert(other)
                XCTAssertTrue(batches.isEmpty)
                XCTAssertEqual(voice.phase, .editing)
                insert(target)
                insert(target)
                let text = "检查 文件 🐛 "
                let paste = bracketed ? "\u{1b}[200~\(text)\u{1b}[201~" : text
                XCTAssertEqual(batches, [paste + (submit ? "\r" : "")])
                XCTAssertEqual(voice.phase, .idle)
                XCTAssertTrue(voice.text.isEmpty)
            }
        }
    }

    @MainActor func testTapStopsOnceAndIgnoresTapsWhileFinishing() async throws {
        let voice = VoiceInput(loadRefiner: { nil })
        let target = VoiceTarget(connection: UUID(), session: "main", epoch: 1, tab: 1)
        let (stream, sink) = VoiceAudio.makeStream()
        voice.start(target: target, provider: Example(), audio: stream)
        sink.yield(Data("第一段".utf8))
        try await waitFor { voice.text == "第一段" }
        XCTAssertFalse(voice.panelVisible)
        voice.toggleRecording(target: target)
        XCTAssertEqual(voice.phase, .finishing)
        voice.toggleRecording(target: target)
        XCTAssertEqual(voice.phase, .finishing)
        sink.finish()
        try await waitFor { voice.phase == .editing }
        XCTAssertTrue(voice.canInsert(into: target))
        XCTAssertEqual(voice.text, "最终结果")

        let (append, more) = VoiceAudio.makeStream()
        voice.start(target: target, provider: Example(), audio: append)
        XCTAssertTrue(voice.panelVisible)
        voice.toggleRecording(target: target)
        XCTAssertTrue(voice.panelVisible)
        more.finish()
        try await waitFor { voice.phase == .editing }
        XCTAssertEqual(voice.text, "最终结果最终结果")
    }

    @MainActor func testAppleTrialHasNoKeyOrInsertionTarget() async throws {
        XCTAssertTrue(try VoiceProvider.apple.recognizer() is AppleASR)
        let voice = VoiceInput(loadRefiner: { nil })
        voice.tryVoice()
        let terminal = VoiceTarget(connection: UUID(), session: "main", epoch: 1, tab: 1)
        let (stream, sink) = VoiceAudio.makeStream()
        voice.start(target: terminal, provider: Example(), audio: stream)
        voice.release()
        sink.finish()
        try await waitFor { voice.phase == .editing }
        XCTAssertEqual(voice.text, "最终结果")
        XCTAssertNil(voice.target)
        XCTAssertFalse(voice.canInsert(into: terminal))
        voice.minimize()
        voice.restore()
        XCTAssertNil(voice.target)
        XCTAssertFalse(voice.canInsert(into: nil))
    }

    func testNoRefinementWithoutKeyOrAfterEndpointChange() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try DeepSeekRefinement.endpoint("")
        func config(_ key: String) throws -> VoiceRefiner? {
            let data = try JSONEncoder().encode(DeepSeekRefinement.Credential(endpoint: url, key: key))
            return try DeepSeekRefinement.configured(data: data, defaults: defaults)
        }
        XCTAssertNil(try DeepSeekRefinement.configured(data: nil, defaults: defaults))
        XCTAssertNil(try config("  "))
        XCTAssertNotNil(try config("test"))
        defaults.set("https://example.com", forKey: DeepSeekRefinement.addressKey)
        XCTAssertThrowsError(try config("test"))
        XCTAssertThrowsError(try VoiceSecret.validate("test key"))
    }

    func testEnglishCleanupInstructionsPreserveChineseInput() throws {
        let url = try DeepSeekRefinement.endpoint("")
        let client = DeepSeekRefinement(credential: .init(endpoint: url, key: "test"), prompt: DeepSeekRefinement.defaultPrompt)
        let input = "先别改代码，看看 SwiftUI 为什么会跳到顶部。"
        let data = try XCTUnwrap(client.request(for: input).httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let instructions = try XCTUnwrap(body["instructions"] as? String)
        XCTAssertTrue(instructions.contains("speaker's original language"))
        XCTAssertEqual(body["input"] as? String, input)
    }

    func testDeepSeekResponsesAPI() throws {
        let url = try DeepSeekRefinement.endpoint("https://example.com/v1/")
        XCTAssertEqual(url.absoluteString, "https://example.com/v1/responses")
        XCTAssertEqual(try DeepSeekRefinement.endpoint(url.absoluteString + "/"), url)
        XCTAssertEqual(try DeepSeekRefinement.endpoint(" ").absoluteString, "https://api.deepseek.com/responses")
        for bad in ["http://example.com", "https://user@example.com", "https://example.com?a=b", "file:///tmp/a"] {
            XCTAssertThrowsError(try DeepSeekRefinement.endpoint(bad))
        }
        let client = DeepSeekRefinement(credential: .init(endpoint: url, key: "test"), prompt: "只补标点")
        let request = try client.request(for: "修复 foo.bar()")
        XCTAssertEqual(request.url, url)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "deepseek-flash")
        XCTAssertEqual(body["input"] as? String, "修复 foo.bar()")
        XCTAssertEqual(body["instructions"] as? String, "只补标点")
        XCTAssertEqual(body["reasoning"] as? [String: String], ["effort": "none"])
        let response = """
        {"status":"completed","output":[
            {"type":"reasoning","content":[{"type":"reasoning_text","text":"ignored"}]},
            {"type":"message","role":"assistant","content":[
              {"type":"output_text","text":"修复 "},{"type":"output_text","text":"foo.bar()。"}]}]}
        """
        XCTAssertEqual(try DeepSeekRefinement.result(Data(response.utf8), status: 200), "修复 foo.bar()。")
        for code in [401, 403, 429, 500] {
            XCTAssertThrowsError(try DeepSeekRefinement.result(Data(response.utf8), status: code))
        }
        for broken in ["{}", response.replacingOccurrences(of: "completed", with: "incomplete"),
                       response.replacingOccurrences(of: "output_text", with: "refusal")] {
            XCTAssertThrowsError(try DeepSeekRefinement.result(Data(broken.utf8), status: 200))
        }
    }

    @MainActor func testRefineOnlyFinalNewSpeechAndRestoreOriginal() async throws {
        let voice = VoiceInput(loadRefiner: {
            return { input in
                XCTAssertEqual(input, "最终结果")
                return "规整结果。"
            }
        })
        voice.tryVoice()
        voice.text = "保留手动输入 🐛"
        let (stream, sink) = VoiceAudio.makeStream()
        voice.start(target: nil, provider: Example(), audio: stream)
        sink.yield(Data("临时识别".utf8))
        try await waitFor { voice.text.hasSuffix("临时识别") }
        voice.release()
        sink.finish()
        try await waitFor { voice.phase == .editing }
        XCTAssertEqual(voice.text, "保留手动输入 🐛规整结果。")
        voice.useOriginal()
        XCTAssertEqual(voice.text, "保留手动输入 🐛最终结果")
        XCTAssertNil(voice.original)
        XCTAssertEqual(voice.selection.location, voice.text.utf16.count)
    }

    @MainActor func testRefinementErrorAndSkipKeepDraft() async throws {
        let failure = VoiceInput(loadRefiner: { { _ in throw URLError(.timedOut) } })
        let skip = VoiceInput(loadRefiner: { { _ in
            try? await Task.sleep(for: .seconds(5))
            return "迟到的结果"
        } })
        for voice in [failure, skip] {
            let target = VoiceTarget(connection: UUID(), session: "a", epoch: 1, tab: 1)
            let (stream, sink) = VoiceAudio.makeStream()
            voice.start(target: target, provider: Example(), audio: stream)
            voice.release()
            sink.finish()
            if voice === skip {
                try await waitFor { voice.phase == .refining }
                XCTAssertTrue(voice.panelVisible)
                XCTAssertFalse(voice.canInsert(into: target))
                voice.useOriginal()
            }
            try await waitFor { voice.phase == .editing }
            XCTAssertEqual(voice.text, "最终结果")
            XCTAssertTrue(voice.canInsert(into: target))
            voice.text = "手动编辑"
            try await Task.sleep(for: .milliseconds(25))
            XCTAssertEqual(voice.text, "手动编辑")
        }
        XCTAssertNotNil(failure.message)
        XCTAssertNil(skip.message)
    }

    func testCaptureConvertsStereoAndRetainsSilence() async throws {
        let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4800))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<2 {
            samples[channel].update(repeating: 0, count: 4800)
        }
        let (audio, sink) = VoiceAudio.makeStream()
        let converter = try XCTUnwrap(VoiceConverter(input: input, sink: sink))
        for _ in 0..<10 { converter.convert(buffer) }
        converter.finish()
        var output = Data()
        for try await chunk in audio { output.append(chunk) }
        XCTAssertEqual(output.count, 32000)
        XCTAssertTrue(output.allSatisfy { $0 == 0 })
    }
}
