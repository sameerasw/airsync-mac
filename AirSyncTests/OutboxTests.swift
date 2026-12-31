import XCTest

final class OutboxTests: XCTestCase {

    private let ackSample = #"{"type":"ack","data":{"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d"}}"#
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func bound(maxItems: Int = 100, maxBytes: Int = 2 * 1024 * 1024) -> Outbox {
        var outbox = Outbox(maxItems: maxItems, maxBytes: maxBytes)
        outbox.bind("device-a")
        return outbox
    }

    private func item(_ id: String, _ kind: Outbox.Kind = .notification, at offset: TimeInterval = 0, key: String? = nil,
                      payload: Data = Data("{}".utf8), written: Bool = false, transient: Bool = false, sensitive: Bool = false) -> Outbox.Item {
        Outbox.Item(id: id, kind: kind, payload: payload, createdAt: start.addingTimeInterval(offset),
                    key: key ?? id, transient: transient, sensitive: sensitive, written: written)
    }

    private func ids(_ outbox: inout Outbox, at offset: TimeInterval = 0) -> [String] {
        outbox.pending(now: start.addingTimeInterval(offset)).map(\.id)
    }

    func testAckRemovesItem() {
        var outbox = bound()
        outbox.add(item("a"), now: start)
        outbox.add(item("b"), now: start)
        XCTAssertTrue(outbox.ack("a"))
        XCTAssertEqual(ids(&outbox), ["b"])
    }

    func testAckOfUnknownIdIsHarmless() {
        var outbox = bound()
        outbox.add(item("a"), now: start)
        XCTAssertFalse(outbox.ack("zzz"))
        XCTAssertEqual(ids(&outbox), ["a"])
    }

    func testResendKeepsIdTimestampAndOrder() {
        var outbox = bound()
        let first = MessageEnvelope.stamp(Data(#"{"type":"notificationAction","data":{"id":"n1"}}"#.utf8), id: UUID(), ts: 10)
        let second = MessageEnvelope.stamp(Data(#"{"type":"clipboardUpdate","data":{"text":"x"}}"#.utf8), id: UUID(), ts: 20)
        outbox.add(item("a", .action, payload: first, written: true), now: start)
        outbox.add(item("b", .clipboard, at: 1, payload: second), now: start)

        let pending = outbox.pending(now: start.addingTimeInterval(5))
        XCTAssertEqual(pending.map(\.id), ["a", "b"])
        XCTAssertEqual(pending[0].payload, first)
        XCTAssertEqual(MessageEnvelope.stamp(pending[0].payload), first)
    }

    func testEnvelopeIsNotStampedTwice() {
        let once = MessageEnvelope.stamp(Data(#"{"type":"ping","data":{}}"#.utf8), id: UUID(), ts: 1)
        XCTAssertEqual(MessageEnvelope.stamp(once, id: UUID(), ts: 2), once)
        XCTAssertEqual(MessageEnvelope.stamp(Data(" ".utf8) + once), Data(" ".utf8) + once)
    }

    func testDuplicateIdIsSeenOnce() {
        var recent = RecentIds(capacity: 3)
        XCTAssertTrue(recent.firstSighting("a"))
        XCTAssertFalse(recent.firstSighting("a"))
        _ = recent.firstSighting("b")
        _ = recent.firstSighting("c")
        _ = recent.firstSighting("d")
        XCTAssertTrue(recent.firstSighting("a"))
    }

    func testNewerNotificationReplacesOlder() {
        var outbox = bound()
        outbox.add(item("a", key: "n1"), now: start)
        outbox.add(item("b", key: "n2"), now: start)
        outbox.add(item("c", at: 1, key: "n1"), now: start)
        XCTAssertEqual(ids(&outbox, at: 1), ["b", "c"])
    }

    func testDismissalRemovesQueuedNotification() {
        var outbox = bound()
        outbox.add(item("a", key: "n1"), now: start)
        XCTAssertFalse(outbox.add(item("d", .dismissal, key: "n1"), now: start))
        XCTAssertEqual(ids(&outbox), [])

        outbox.add(item("b", key: "n2", written: true), now: start)
        XCTAssertTrue(outbox.add(item("e", .dismissal, key: "n2"), now: start))
        XCTAssertEqual(ids(&outbox), ["e"])
    }

    func testTransientNotificationsAreNotQueued() {
        var outbox = bound()
        XCTAssertFalse(outbox.add(item("a", transient: true), now: start))
    }

    func testClipboardKeepsLatestOnly() {
        var outbox = bound()
        outbox.add(item("a", .clipboard), now: start)
        outbox.add(item("b", .clipboard, at: 1), now: start)
        XCTAssertEqual(ids(&outbox, at: 1), ["b"])
    }

    func testClipboardDroppedWhenNewerArrivesFromPhone() {
        var outbox = bound()
        outbox.add(item("a", .clipboard, at: 5), now: start)
        outbox.noteIncomingClipboard(now: start.addingTimeInterval(10))
        XCTAssertEqual(ids(&outbox, at: 10), [])
        XCTAssertFalse(outbox.add(item("b", .clipboard, at: 9), now: start.addingTimeInterval(11)))
        XCTAssertTrue(outbox.add(item("c", .clipboard, at: 12), now: start.addingTimeInterval(12)))
    }

    func testSensitiveClipboardIsNeverQueued() {
        var outbox = bound()
        XCTAssertFalse(outbox.add(item("a", .clipboard, sensitive: true), now: start))
        XCTAssertFalse(outbox.add(item("b", .clipboard, written: true, sensitive: true), now: start))
    }

    func testItemsExpire() {
        var outbox = bound()
        outbox.add(item("n"), now: start)
        outbox.add(item("c", .clipboard), now: start)
        outbox.add(item("x", .action, written: true), now: start)
        XCTAssertEqual(ids(&outbox, at: Outbox.shortTTL), ["n"])
        XCTAssertEqual(ids(&outbox, at: Outbox.ttl - 1), ["n"])
        XCTAssertEqual(ids(&outbox, at: Outbox.ttl), [])
    }

    func testCountLimitDropsOldest() {
        var outbox = bound(maxItems: 3)
        for i in 1...5 { outbox.add(item("\(i)"), now: start) }
        XCTAssertEqual(ids(&outbox), ["3", "4", "5"])
    }

    func testSizeLimitDropsOldest() {
        var outbox = bound(maxBytes: 100)
        outbox.add(item("a", payload: Data(count: 60)), now: start)
        outbox.add(item("b", payload: Data(count: 60)), now: start)
        XCTAssertEqual(ids(&outbox), ["b"])
        outbox.add(item("c", payload: Data(count: 120)), now: start)
        XCTAssertEqual(ids(&outbox), [])
    }

    func testDifferentDeviceClears() {
        var outbox = bound()
        outbox.add(item("a"), now: start)
        outbox.bind("device-a")
        XCTAssertEqual(ids(&outbox), ["a"])
        outbox.bind("device-b")
        XCTAssertEqual(ids(&outbox), [])
    }

    func testManualDisconnectClearsAndStopsQueueing() {
        var outbox = bound()
        outbox.add(item("a"), now: start)
        outbox.clear()
        XCTAssertEqual(ids(&outbox), [])
        XCTAssertFalse(outbox.add(item("b"), now: start))
        XCTAssertNil(outbox.owner)
    }

    func testUnpairedNeverQueues() {
        var outbox = Outbox()
        XCTAssertFalse(outbox.add(item("a"), now: start))
    }

    func testOldPeerItemIsDoneOnceWritten() {
        var outbox = bound()
        outbox.add(item("a", .clipboard), now: start)
        for queued in outbox.pending(now: start) { outbox.remove(queued.id) }
        XCTAssertEqual(ids(&outbox), [])
    }

    func testActionsAreNotQueuedOffline() {
        var outbox = bound()
        XCTAssertFalse(outbox.add(item("a", .action), now: start))
        XCTAssertTrue(outbox.add(item("b", .action, written: true), now: start))
        XCTAssertEqual(ids(&outbox, at: Outbox.shortTTL), [])
    }

    func testValidatesIds() {
        XCTAssertTrue(Outbox.isValidId("3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d"))
        XCTAssertFalse(Outbox.isValidId(#"a"b"#))
        XCTAssertFalse(Outbox.isValidId(""))
        XCTAssertFalse(Outbox.isValidId(nil))
        XCTAssertFalse(Outbox.isValidId(String(repeating: "a", count: 65)))
    }

    func testAckJSONMatchesSharedSample() throws {
        XCTAssertEqual(String(decoding: Outbox.ackJSON("3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d"), as: UTF8.self), ackSample)
        let message = try JSONDecoder().decode(Message.self, from: Data(ackSample.utf8))
        XCTAssertEqual(message.type, .ack)
        XCTAssertEqual((message.data.value as? [String: Any])?["id"] as? String, "3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d")
    }
}
