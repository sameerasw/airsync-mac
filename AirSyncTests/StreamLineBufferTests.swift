import XCTest

final class StreamLineBufferTests: XCTestCase {

    func testSplitsCompleteLines() {
        var buffer = StreamLineBuffer()
        XCTAssertEqual(buffer.append(Data("{\"a\":1}\n{\"b\":2}\n".utf8)), [Data("{\"a\":1}".utf8), Data("{\"b\":2}".utf8)])
    }

    func testKeepsPartialLineUntilNewline() {
        var buffer = StreamLineBuffer()
        XCTAssertEqual(buffer.append(Data("{\"title\":\"ආයු".utf8)), [])
        XCTAssertEqual(buffer.append(Data("බෝවන් 🎉\"}\n".utf8)), [Data("{\"title\":\"ආයුබෝවන් 🎉\"}".utf8)])
    }

    func testSplitUtf8ScalarAcrossChunks() {
        let line = Data("{\"t\":\"🎉\"}\n".utf8)
        var buffer = StreamLineBuffer()
        XCTAssertEqual(buffer.append(line.prefix(8)), [])
        let out = buffer.append(line.dropFirst(8))
        XCTAssertEqual(out.map { String(data: $0, encoding: .utf8) }, ["{\"t\":\"🎉\"}"])
    }

    func testSkipsEmptyLinesAndResets() {
        var buffer = StreamLineBuffer()
        XCTAssertEqual(buffer.append(Data("\n\nx".utf8)), [])
        buffer.reset()
        XCTAssertEqual(buffer.append(Data("y\n".utf8)), [Data("y".utf8)])
    }
}
