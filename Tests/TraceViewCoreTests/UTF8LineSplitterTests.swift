import XCTest
@testable import TraceViewCore

/// Covers turning raw pipe chunks into lines for the remote (SSH) stream,
/// where a read can end in the middle of a multi-byte character.
final class UTF8LineSplitterTests: XCTestCase {

    func testCharacterSplitAcrossChunksIsKept() {
        // "café ✓\n" with the cut inside "é" (0xC3 0xA9) — decoding the
        // first chunk alone fails, which used to drop it.
        let bytes = Data("café ✓\nnext\n".utf8)
        let cut = bytes.firstIndex(of: 0xC3)! + 1
        var splitter = UTF8LineSplitter()
        let first = splitter.append(bytes[..<cut])
        let second = splitter.append(bytes[cut...])
        XCTAssertEqual(first, [])
        XCTAssertEqual(second.filter { !$0.isEmpty }, ["café ✓", "next"])
    }

    func testPartialLineWaitsForItsNewline() {
        var splitter = UTF8LineSplitter()
        XCTAssertEqual(splitter.append(Data("one\ntw".utf8)).filter { !$0.isEmpty }, ["one"])
        XCTAssertEqual(splitter.append(Data("o\n".utf8)).filter { !$0.isEmpty }, ["two"])
    }

    func testInvalidUTF8IsReplacedNotDropped() {
        // A Latin-1 "é" (0xE9) is not valid UTF-8 on its own.
        var data = Data("caf".utf8)
        data.append(0xE9)
        data.append(contentsOf: Array("\nok\n".utf8))
        var splitter = UTF8LineSplitter()
        let lines = splitter.append(data).filter { !$0.isEmpty }
        XCTAssertEqual(lines, ["caf\u{FFFD}", "ok"])
    }

    func testFinishReturnsLastLineWithoutNewline() {
        var splitter = UTF8LineSplitter()
        _ = splitter.append(Data("a\nlast".utf8))
        XCTAssertEqual(splitter.finish(), ["last"])
        XCTAssertEqual(splitter.finish(), [])
    }

    func testCRLFLinesSplitCleanly() {
        var splitter = UTF8LineSplitter()
        let lines = splitter.append(Data("a\r\nb\r\n".utf8)).filter { !$0.isEmpty }
        XCTAssertEqual(lines, ["a", "b"])
    }
}
