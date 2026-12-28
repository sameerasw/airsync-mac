import CryptoKit
import XCTest

final class SessionAuthTests: XCTestCase {

    private let key = SymmetricKey(data: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=")!)
    private let clientNonce = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=")!
    private let serverNonce = Data(base64Encoded: "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8=")!
    private let serverProof = Data(base64Encoded: "qTZKBW43ijgBnzoLpL1F1kxmekra2P21+19Rz2/7njE=")!
    private let clientProof = Data(base64Encoded: "R5HzAd37ndsZR5o39WsAlENPfJl2bOSiUfzbseinrJs=")!

    private func challenged(at now: Date = Date()) -> SessionAuth {
        var auth = SessionAuth()
        _ = auth.hello(clientNonce: clientNonce, key: key, serverNonce: serverNonce, now: now)
        return auth
    }

    func testMatchesVector() {
        let authKey = AuthProof.authKey(from: key).withUnsafeBytes { Data($0) }
        XCTAssertEqual(authKey.base64EncodedString(), "aAONz/WMrPxQid2V734a+0Nh62cwgISDl/gPr9qrBAI=")
        XCTAssertEqual(AuthProof.serverProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce), serverProof)
        XCTAssertEqual(AuthProof.clientProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce), clientProof)
        XCTAssertTrue(AuthProof.isValidClientProof(clientProof, key: key, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    func testRejectsWrongKey() {
        let other = SymmetricKey(data: Data(repeating: 7, count: 32))
        XCTAssertFalse(AuthProof.isValidClientProof(clientProof, key: other, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    func testRejectsReflectedServerProof() {
        XCTAssertFalse(AuthProof.isValidClientProof(serverProof, key: key, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    func testRejectsChangedNonce() {
        var changed = serverNonce
        changed[0] ^= 1
        XCTAssertFalse(AuthProof.isValidClientProof(clientProof, key: key, clientNonce: clientNonce, serverNonce: changed))
        XCTAssertFalse(AuthProof.isValidClientProof(clientProof, key: key, clientNonce: serverNonce, serverNonce: clientNonce))
    }

    func testRejectsWrongLengthsAndBadBase64() {
        XCTAssertNil(AuthProof.decode(nil))
        XCTAssertNil(AuthProof.decode(42))
        XCTAssertNil(AuthProof.decode("not base64!"))
        XCTAssertNil(AuthProof.decode(Data(count: 31).base64EncodedString()))
        XCTAssertNil(AuthProof.decode(Data(count: 33).base64EncodedString()))
        XCTAssertEqual(AuthProof.decode(clientNonce.base64EncodedString()), clientNonce)
        XCTAssertFalse(AuthProof.isValidClientProof(clientProof.prefix(16), key: key, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    func testNoncesAreRandom() {
        XCTAssertEqual(AuthProof.nonce().count, 32)
        XCTAssertNotEqual(AuthProof.nonce(), AuthProof.nonce())
    }

    func testFullSuccessReleasesHeldMessagesInOrder() {
        var auth = SessionAuth()
        XCTAssertEqual(auth.receive(Data("before".utf8)), .pass)
        XCTAssertEqual(auth.hello(clientNonce: clientNonce, key: key, serverNonce: serverNonce), .challenge(serverNonce: serverNonce, proof: serverProof))
        XCTAssertEqual(auth.receive(Data("one".utf8)), .hold)
        XCTAssertEqual(auth.receive(Data("two".utf8)), .hold)
        XCTAssertEqual(auth.response(proof: clientProof, key: key), .authenticated(held: [Data("one".utf8), Data("two".utf8)]))
        XCTAssertEqual(auth.phase, .authenticated)
        XCTAssertEqual(auth.receive(Data("after".utf8)), .pass)
    }

    func testBadResponseCloses() {
        var auth = challenged()
        XCTAssertEqual(auth.response(proof: serverProof, key: key), .close("bad authResponse"))
        var missing = challenged()
        XCTAssertEqual(missing.response(proof: nil, key: key), .close("bad authResponse"))
    }

    func testBadHelloCloses() {
        var auth = SessionAuth()
        XCTAssertEqual(auth.hello(clientNonce: Data(count: 16), key: key), .close("bad authHello"))
        var noKey = SessionAuth()
        XCTAssertEqual(noKey.hello(clientNonce: clientNonce, key: nil), .close("bad authHello"))
    }

    func testHeldCountLimit() {
        var auth = challenged()
        for _ in 0..<SessionAuth.maxHeldCount {
            XCTAssertEqual(auth.receive(Data("x".utf8)), .hold)
        }
        XCTAssertEqual(auth.receive(Data("x".utf8)), .close("too much data before authentication"))
    }

    func testHeldSizeLimit() {
        var auth = challenged()
        XCTAssertEqual(auth.receive(Data(count: SessionAuth.maxHeldBytes)), .hold)
        XCTAssertEqual(auth.receive(Data(count: 1)), .close("too much data before authentication"))
    }

    func testTimeoutDecision() {
        let start = Date()
        let auth = challenged(at: start)
        XCTAssertFalse(auth.isExpired(now: start.addingTimeInterval(4.9)))
        XCTAssertTrue(auth.isExpired(now: start.addingTimeInterval(5)))
        XCTAssertFalse(SessionAuth().isExpired(now: start.addingTimeInterval(60)))

        var done = challenged(at: start)
        _ = done.response(proof: clientProof, key: key)
        XCTAssertFalse(done.isExpired(now: start.addingTimeInterval(60)))
    }

    func testDuplicateHelloCloses() {
        var auth = challenged()
        XCTAssertEqual(auth.hello(clientNonce: clientNonce, key: key), .close("duplicate authHello"))
        var done = challenged()
        _ = done.response(proof: clientProof, key: key)
        XCTAssertEqual(done.hello(clientNonce: clientNonce, key: key), .close("duplicate authHello"))
    }

    func testResponseWithoutHelloCloses() {
        var auth = SessionAuth()
        XCTAssertEqual(auth.response(proof: clientProof, key: key), .close("authResponse without challenge"))
        var done = challenged()
        _ = done.response(proof: clientProof, key: key)
        XCTAssertEqual(done.response(proof: clientProof, key: key), .close("authResponse without challenge"))
    }

    func testDeviceDecisions() {
        let open = SessionAuth()
        XCTAssertFalse(open.allowsDevice(version: 2, deviceId: "a", isPrimary: false, knownIds: []))
        XCTAssertTrue(open.allowsDevice(version: nil, deviceId: "a", isPrimary: false, knownIds: []))
        XCTAssertTrue(open.allowsDevice(version: nil, deviceId: nil, isPrimary: false, knownIds: ["a"]))
        XCTAssertFalse(open.allowsDevice(version: nil, deviceId: "a", isPrimary: false, knownIds: ["a"]))
        XCTAssertTrue(open.allowsDevice(version: nil, deviceId: "a", isPrimary: true, knownIds: ["a"]))

        var done = challenged()
        _ = done.response(proof: clientProof, key: key)
        XCTAssertTrue(done.allowsDevice(version: 2, deviceId: "a", isPrimary: false, knownIds: ["a"]))
    }

    func testKnownIdsAreStoredAndCleared() throws {
        let suite = "SessionAuthTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let devices = AuthenticatedDevices(defaults: defaults)
        devices.insert("a")
        devices.insert("a")
        devices.insert("")
        XCTAssertEqual(AuthenticatedDevices(defaults: defaults).ids, ["a"])

        devices.removeAll()
        XCTAssertEqual(devices.ids, [])
        XCTAssertTrue(SessionAuth().allowsDevice(version: nil, deviceId: "a", isPrimary: false, knownIds: devices.ids))
    }
}
