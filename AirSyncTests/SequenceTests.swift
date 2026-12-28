import CryptoKit
import XCTest

final class SequenceTests: XCTestCase {

    private let key = SymmetricKey(data: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=")!)
    private let clientNonce = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
    private let serverNonce = Data(base64Encoded: "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8=")!
    private let clientSid = "nW2HuhvDPNGll+cPbbTRrA=="
    private let serverSid = "fjDU5AOhJ91ePIgAB5a+AA=="
    private let sample = #"{"sid":"nW2HuhvDPNGll+cPbbTRrA==","seq":7,"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1767000000000,"type":"ping","data":{}}"#

    private func authenticated(clientNonce: Data? = nil, serverNonce: Data? = nil) -> SessionAuth {
        var auth = SessionAuth()
        let cn = clientNonce ?? self.clientNonce
        let sn = serverNonce ?? self.serverNonce
        _ = auth.hello(clientNonce: cn, key: key, serverNonce: sn)
        _ = auth.response(proof: AuthProof.clientProof(key: key, clientNonce: cn, serverNonce: sn), key: key)
        return auth
    }

    func testMatchesVector() {
        XCTAssertEqual(AuthProof.sessionId(.client, key: key, clientNonce: clientNonce, serverNonce: serverNonce), clientSid)
        XCTAssertEqual(AuthProof.sessionId(.server, key: key, clientNonce: clientNonce, serverNonce: serverNonce), serverSid)
        let auth = authenticated()
        XCTAssertEqual(auth.clientSid, clientSid)
        XCTAssertEqual(auth.serverSid, serverSid)
    }

    func testDirectionalIdsDiffer() {
        let auth = authenticated()
        XCTAssertNotEqual(auth.clientSid, auth.serverSid)
    }

    func testRejectsReplayFromAnotherConnection() {
        var current = authenticated(serverNonce: AuthProof.nonce())
        XCTAssertEqual(current.acceptSequence(sid: clientSid, seq: 1), "wrong sid")
        XCTAssertNil(current.acceptSequence(sid: current.clientSid, seq: 1))
    }

    func testRejectsDuplicateAndLowerSeq() {
        var auth = authenticated()
        XCTAssertNil(auth.acceptSequence(sid: clientSid, seq: 5))
        XCTAssertEqual(auth.acceptSequence(sid: clientSid, seq: 5), "stale seq")
        XCTAssertEqual(auth.acceptSequence(sid: clientSid, seq: 4), "stale seq")
    }

    func testAcceptsGap() {
        var auth = authenticated()
        XCTAssertNil(auth.acceptSequence(sid: clientSid, seq: 1))
        XCTAssertNil(auth.acceptSequence(sid: clientSid, seq: 9))
    }

    func testRejectsReflectedMessage() {
        var auth = authenticated()
        XCTAssertEqual(auth.acceptSequence(sid: serverSid, seq: 1), "wrong sid")
    }

    func testRejectsMissingSidOrSeq() {
        var auth = authenticated()
        XCTAssertEqual(auth.acceptSequence(sid: nil, seq: 1), "missing sid or seq")
        XCTAssertEqual(auth.acceptSequence(sid: clientSid, seq: nil), "missing sid or seq")
    }

    func testRejectsZeroNegativeAndBadTypes() throws {
        var auth = authenticated()
        XCTAssertEqual(auth.acceptSequence(sid: clientSid, seq: 0), "stale seq")
        XCTAssertEqual(auth.acceptSequence(sid: clientSid, seq: -3), "stale seq")
        for json in [
            #"{"sid":"x","seq":"5","type":"ping","data":{}}"#,
            #"{"sid":"x","seq":1.5,"type":"ping","data":{}}"#,
            #"{"sid":"x","seq":99999999999999999999,"type":"ping","data":{}}"#,
            #"{"sid":5,"seq":1,"type":"ping","data":{}}"#
        ] {
            let message = try JSONDecoder().decode(Message.self, from: Data(json.utf8))
            XCTAssertTrue(message.sid == nil || message.seq == nil, json)
            XCTAssertEqual(auth.acceptSequence(sid: message.sid, seq: message.seq), "missing sid or seq")
        }
    }

    func testDroppedMessageDoesNotAdvanceState() {
        var auth = authenticated()
        XCTAssertNil(auth.acceptSequence(sid: clientSid, seq: 3))
        XCTAssertEqual(auth.acceptSequence(sid: "forged", seq: 100), "wrong sid")
        XCTAssertNil(auth.acceptSequence(sid: clientSid, seq: 4))
    }

    func testOldPeerIsUnchecked() {
        var open = SessionAuth()
        XCTAssertNil(open.acceptSequence(sid: nil, seq: nil))
        XCTAssertNil(open.nextSeq())
        var challenged = SessionAuth()
        _ = challenged.hello(clientNonce: clientNonce, key: key, serverNonce: serverNonce)
        XCTAssertNil(challenged.nextSeq())
    }

    func testSendingSeqStartsAtOneAndIncrements() {
        var auth = authenticated()
        XCTAssertEqual(auth.nextSeq(), 1)
        XCTAssertEqual(auth.nextSeq(), 2)
        XCTAssertEqual(auth.nextSeq(), 3)
    }

    func testResendKeepsIdAndTimestampWithFreshSequence() throws {
        let stamped = MessageEnvelope.stamp(Data(#"{"type":"clipboardUpdate","data":{"text":"x"}}"#.utf8), id: UUID(), ts: 42)
        let first = try JSONDecoder().decode(Message.self, from: MessageEnvelope.sequence(MessageEnvelope.stamp(stamped), sid: serverSid, seq: 1))
        let again = try JSONDecoder().decode(Message.self, from: MessageEnvelope.sequence(MessageEnvelope.stamp(stamped), sid: serverSid, seq: 8))
        XCTAssertEqual(first.id, again.id)
        XCTAssertEqual(first.ts, 42)
        XCTAssertEqual(again.ts, 42)
        XCTAssertEqual(first.seq, 1)
        XCTAssertEqual(again.seq, 8)
    }

    func testSequenceHandlesEmptyAndNonObjects() {
        XCTAssertEqual(String(decoding: MessageEnvelope.sequence(Data("{}".utf8), sid: "s", seq: 1), as: UTF8.self), #"{"sid":"s","seq":1}"#)
        XCTAssertEqual(MessageEnvelope.sequence(Data("[1]".utf8), sid: "s", seq: 1), Data("[1]".utf8))
    }

    func testConcurrentSendersGetStrictlyIncreasingWireOrder() {
        let lock = NSLock()
        var auth = authenticated()
        var wire: [Int64] = []
        DispatchQueue.concurrentPerform(iterations: 2000) { _ in
            lock.lock()
            if let seq = auth.nextSeq() { wire.append(seq) }
            lock.unlock()
        }
        XCTAssertEqual(wire, Array(1...2000))
    }

    func testDecodesSharedSample() throws {
        let message = try JSONDecoder().decode(Message.self, from: Data(sample.utf8))
        XCTAssertEqual(message.sid, clientSid)
        XCTAssertEqual(message.seq, 7)
        XCTAssertEqual(message.type, .unknown)
        var auth = authenticated()
        XCTAssertNil(auth.acceptSequence(sid: message.sid, seq: message.seq))
        let built = MessageEnvelope.sequence(
            Data(#"{"v":2,"id":"3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d","ts":1767000000000,"type":"ping","data":{}}"#.utf8),
            sid: clientSid, seq: 7)
        XCTAssertEqual(String(decoding: built, as: UTF8.self), sample)
    }
}
