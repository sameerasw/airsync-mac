import XCTest

final class MessageEnvelopeTests: XCTestCase {

    private let sample = #"{"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1767000000000,"type":"clipboardUpdate","data":{"text":"say \"hi\" ආයුබෝවන් 🎉"},"extra":{"nested":[1,2]}}"#

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func stamp(_ json: String) -> String {
        String(decoding: MessageEnvelope.stamp(Data(json.utf8), id: UUID(uuidString: "3F2B8C1E-9A4D-4E7B-8C21-5D6F0A1B2C3D")!, ts: 1), as: UTF8.self)
    }

    func testAddsVersionIdAndTimestamp() throws {
        let before = Int64(Date().timeIntervalSince1970 * 1000)
        let json = try object(MessageEnvelope.stamp(Data(#"{"type":"ping","data":{}}"#.utf8)))
        let after = Int64(Date().timeIntervalSince1970 * 1000)

        XCTAssertEqual(json["v"] as? Int, 2)
        let id = try XCTUnwrap(json["id"] as? String)
        XCTAssertEqual(UUID(uuidString: id)?.uuidString.lowercased(), id)
        let ts = try XCTUnwrap((json["ts"] as? NSNumber)?.int64Value)
        XCTAssertTrue((before...after).contains(ts))
    }

    func testKeepsTypeAndDataUnchanged() throws {
        let original = #"{"type":"clipboardUpdate","data":{"text":"say \"hi\" \\ ආයුබෝවන් 🎉\n"}}"#
        let stamped = stamp(original)

        XCTAssertEqual(stamped, #"{"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1,"type":"clipboardUpdate","data":{"text":"say \"hi\" \\ ආයුබෝවන් 🎉\n"}}"#)
        let data = try object(Data(stamped.utf8))["data"] as? [String: String]
        XCTAssertEqual(data?["text"], "say \"hi\" \\ ආයුබෝවන් 🎉\n")
    }

    func testIdsAreUnique() throws {
        let ids = try (1...500).map { _ in
            try object(MessageEnvelope.stamp(Data(#"{"type":"ping","data":{}}"#.utf8)))["id"] as? String
        }
        XCTAssertEqual(Set(ids.compactMap { $0 }).count, 500)
    }

    func testStampsEmptyObject() {
        XCTAssertEqual(stamp("{}"), #"{"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1}"#)
        XCTAssertEqual(stamp(" { } "), #"{"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1 } "#)
    }

    func testLeavesNonObjectsAlone() {
        for input in ["", "   ", "[1,2]", "\"text\"", "null", "{", "}", #"{"type":"ping""#] {
            XCTAssertEqual(stamp(input), input)
        }
    }

    func testDecodesSharedSample() throws {
        let message = try JSONDecoder().decode(Message.self, from: Data(sample.utf8))
        XCTAssertEqual(message.type, .clipboardUpdate)
        XCTAssertEqual(message.v, 2)
        XCTAssertEqual(message.id, "3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d")
        XCTAssertEqual(message.ts, 1767000000000)
        XCTAssertEqual((message.data.value as? [String: Any])?["text"] as? String, "say \"hi\" ආයුබෝවන් 🎉")
    }

    func testDecodesOldMessageWithoutEnvelope() throws {
        let message = try JSONDecoder().decode(Message.self, from: Data(#"{"type":"lockStatus","data":{"isLocked":true}}"#.utf8))
        XCTAssertEqual(message.type, .lockStatus)
        XCTAssertNil(message.v)
        XCTAssertNil(message.id)
        XCTAssertNil(message.ts)
        XCTAssertEqual((message.data.value as? [String: Any])?["isLocked"] as? Bool, true)
    }

    func testDecodesStampedMessage() throws {
        let stamped = MessageEnvelope.stamp(Data(#"{"type":"call_event","data":{"x":1}}"#.utf8))
        let message = try JSONDecoder().decode(Message.self, from: stamped)
        XCTAssertEqual(message.type, .callEvent)
        XCTAssertEqual(message.v, 2)
        XCTAssertNotNil(message.id)
        XCTAssertNotNil(message.ts)
    }

    func testUnknownTypeDecodesAsUnknown() throws {
        let message = try JSONDecoder().decode(Message.self, from: Data(#"{"type":"somethingNew","data":{}}"#.utf8))
        XCTAssertEqual(message.type, .unknown)
        XCTAssertEqual(message.rawType, "somethingNew")
    }

    func testMalformedEnvelopeFieldsAreIgnored() throws {
        let message = try JSONDecoder().decode(Message.self, from: Data(#"{"v":"2","id":7,"ts":"now","type":"pong","data":{}}"#.utf8))
        XCTAssertEqual(message.type, .pong)
        XCTAssertNil(message.v)
        XCTAssertNil(message.id)
        XCTAssertNil(message.ts)
    }
}
