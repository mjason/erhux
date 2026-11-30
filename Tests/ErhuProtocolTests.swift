import XCTest
@testable import ErhuX

final class ErhuProtocolTests: XCTestCase {
    func testDecoderHandlesEverySplitBetweenTwoFrames() throws {
        let first = ErhuFrame(kind: .output, payload: Data([0, 127, 255]))
        let second = ErhuFrame(kind: .detach)
        let bytes = first.encoded + second.encoded
        for split in 0...bytes.count {
            var decoder = ErhuFrame.Decoder()
            let prefix = try decoder.append(bytes.prefix(split))
            let suffix = try decoder.append(bytes.suffix(from: split))
            XCTAssertEqual((prefix + suffix).map(\.encoded), [first.encoded, second.encoded])
            XCTAssertFalse(decoder.hasRemainder)
        }
    }

    func testClipboardRequestsPreserveTheTwoWireFormats() throws {
        let token = Data(repeating: 42, count: 32)
        let screenshot = try ClipboardUpload.screenshot(Data([1])).request(token: token)
        XCTAssertEqual(screenshot.kind.rawValue, 25)
        XCTAssertEqual(screenshot.payload, token)
        let name = "报告 draft.pdf"
        let file = try ClipboardUpload.file(URL(fileURLWithPath: "/tmp/" + name)).request(token: token)
        XCTAssertEqual(file.kind.rawValue, 26)
        XCTAssertEqual(file.payload, token + Data(name.utf8))
    }
}
