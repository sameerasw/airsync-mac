import CoreBluetooth
import XCTest

final class BLECipherTests: XCTestCase {

    private let key = Data(0..<32)
    private let macNonce = Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLw==")!
    private let phoneNonce = Data(base64Encoded: "QEFCQ0RFRkdISUpLTE1OTw==")!
    private let battery = "0000180F-0000-1000-8000-00805F9B34FB"
    private let text = "Hello ආයුබෝවන්"
    private let vectorFrame = Data(base64Encoded: "AQAAAAAAAAABTecqcqzKln0K85863cDRz9BbElSmCbWLRYKxxvgVpSWvYbMpJkStr8GgUHGLGw==")!

    private func mac() -> BLECipher { BLECipher(pairingKey: key, macNonce: macNonce, phoneNonce: phoneNonce, isMac: true) }
    private func phone() -> BLECipher { BLECipher(pairingKey: key, macNonce: macNonce, phoneNonce: phoneNonce, isMac: false) }
    private func seq(_ frame: Data) -> UInt64 { frame[1..<9].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }

    func testMatchesVector() {
        let root = BLECipher.hmac(key, Data("airsync/v2/ble".utf8))
        XCTAssertEqual(root.base64EncodedString(), "2NChVXLmZ8XGxgugr7Q8uxFHMMCrhrINLSbQxjBPF1A=")
        XCTAssertEqual(BLECipher.hmac(root, Data("airsync/v2/ble/phone".utf8) + macNonce + phoneNonce).base64EncodedString(), "AEOIvjmJTOhe++jQqfyv6mLh32UjAeq3ebEqlRAV8MU=")
        XCTAssertEqual(BLECipher.hmac(root, Data("airsync/v2/ble/mac".utf8) + macNonce + phoneNonce).base64EncodedString(), "KCwh4HSfVmSB/lErQfLX6bCaNmBrQsUTM+t+3+uW8f0=")
        XCTAssertEqual(phone().seal(Data(text.utf8), characteristic: battery), vectorFrame)
        XCTAssertEqual(mac().open(vectorFrame, characteristic: battery), Data(text.utf8))
    }

    func testWrongKeyFails() {
        let other = BLECipher(pairingKey: Data(repeating: 9, count: 32), macNonce: macNonce, phoneNonce: phoneNonce)
        XCTAssertNil(other.open(vectorFrame, characteristic: battery))
    }

    func testWrongCharacteristicFails() {
        XCTAssertNil(mac().open(vectorFrame, characteristic: BLEConstants.charClipboardDataNotify.uuidString))
    }

    func testWrongDirectionFails() {
        XCTAssertNil(phone().open(vectorFrame, characteristic: battery))
    }

    func testTamperingAnyPartFails() {
        for i in [0, 1, 8, 9, vectorFrame.count - 17, vectorFrame.count - 1] {
            var copy = vectorFrame
            copy[i] ^= 1
            XCTAssertNil(mac().open(copy, characteristic: battery), "byte \(i)")
        }
    }

    func testReplayIsDropped() {
        let receiver = mac()
        XCTAssertNotNil(receiver.open(vectorFrame, characteristic: battery))
        XCTAssertNil(receiver.open(vectorFrame, characteristic: battery))
    }

    func testOutOfOrderAcrossCharacteristicsIsAccepted() {
        let sender = phone()
        let first = sender.seal(Data("a".utf8), characteristic: BLEConstants.charNotificationData.uuidString)!
        let second = sender.seal(Data("b".utf8), characteristic: BLEConstants.charMediaState.uuidString)!
        let receiver = mac()
        XCTAssertEqual(receiver.open(second, characteristic: BLEConstants.charMediaState.uuidString), Data("b".utf8))
        XCTAssertEqual(receiver.open(first, characteristic: BLEConstants.charNotificationData.uuidString), Data("a".utf8))
    }

    func testOrderIsEnforcedPerCharacteristic() {
        let sender = phone()
        let first = sender.seal(Data("a".utf8), characteristic: battery)!
        let second = sender.seal(Data("b".utf8), characteristic: battery)!
        let receiver = mac()
        XCTAssertEqual(receiver.open(second, characteristic: battery), Data("b".utf8))
        XCTAssertNil(receiver.open(first, characteristic: battery))
    }

    func testFailedFrameDoesNotAdvanceState() {
        let good = phone().seal(Data("a".utf8), characteristic: battery)!
        var forged = good
        forged[2] = 0x7F
        let receiver = mac()
        XCTAssertNil(receiver.open(forged, characteristic: battery))
        XCTAssertEqual(receiver.open(good, characteristic: battery), Data("a".utf8))
    }

    func testNewSessionChangesKeys() {
        let next = BLECipher(pairingKey: key, macNonce: Data(0..<16), phoneNonce: phoneNonce, isMac: false)
        let frame = next.seal(Data(text.utf8), characteristic: battery)!
        XCTAssertNotEqual(frame, vectorFrame)
        XCTAssertNil(mac().open(frame, characteristic: battery))
    }

    func testCounterNeverRepeatsUnderConcurrentSends() {
        let sender = mac()
        let lock = NSLock()
        var seqs: [UInt64] = []
        DispatchQueue.concurrentPerform(iterations: 2000) { _ in
            let frame = sender.seal(Data([1]), characteristic: battery)!
            lock.lock()
            seqs.append(seq(frame))
            lock.unlock()
        }
        XCTAssertEqual(Set(seqs), Set(1...2000))
        XCTAssertEqual(seqs.count, 2000)
    }

    func testShortAndUnknownFramesAreDropped() {
        let receiver = mac()
        XCTAssertNil(receiver.open(Data(), characteristic: battery))
        XCTAssertNil(receiver.open(Data(count: BLECipher.overhead - 1), characteristic: battery))
        var unknown = vectorFrame
        unknown[0] = 0x02
        XCTAssertNil(receiver.open(unknown, characteristic: battery))
    }

    func testEmptyPayloadRoundTrips() {
        let frame = mac().seal(Data(), characteristic: battery)!
        XCTAssertEqual(frame.count, BLECipher.overhead)
        XCTAssertEqual(phone().open(frame, characteristic: battery), Data())
    }

    func testLongTextSurvivesChunkingAtSmallAndLargeMtu() {
        let long = String(repeating: "ආයුබෝවන් 🎉👋🏽 ", count: 200)
        let uuid = BLEConstants.charClipboardDataWrite.uuidString
        for maxLength in [20, 509] {
            let frame = mac().seal(Data(long.utf8), characteristic: uuid)!
            let chunks = BLEFrameReassembler.split(frame, maxValueLength: maxLength)
            XCTAssertTrue(chunks.allSatisfy { $0.count <= maxLength })
            var reassembler = BLEFrameReassembler()
            let rebuilt = chunks.compactMap { reassembler.add($0) }.last!
            XCTAssertEqual(phone().open(rebuilt, characteristic: uuid).map { String(decoding: $0, as: UTF8.self) }, long)
        }
    }

    func testLostChunkDropsOnlyThatMessage() {
        let sender = mac()
        let receiver = phone()
        let uuid = BLEConstants.charMediaControl.uuidString
        let first = BLEFrameReassembler.split(sender.seal(Data(String(repeating: "x", count: 100).utf8), characteristic: uuid)!, maxValueLength: 20)
        let second = BLEFrameReassembler.split(sender.seal(Data(String(repeating: "y", count: 100).utf8), characteristic: uuid)!, maxValueLength: 20)
        var reassembler = BLEFrameReassembler()
        for (i, chunk) in first.enumerated() where i != 2 { XCTAssertNil(reassembler.add(chunk)) }
        let rebuilt = second.compactMap { reassembler.add($0) }.last!
        XCTAssertEqual(receiver.open(rebuilt, characteristic: uuid), Data(String(repeating: "y", count: 100).utf8))
    }

    func testMalformedChunksAreIgnored() {
        var reassembler = BLEFrameReassembler()
        XCTAssertNil(reassembler.add(Data([0, 0])))
        XCTAssertNil(reassembler.add(Data([0, 0, 0, 0, 1])))
        XCTAssertNil(reassembler.add(Data([0, 5, 0, 2, 1])))
    }

    func testMacNeverOffersPlainToEncryptedPhone() {
        XCTAssertEqual(BLEAuthPolicy.helloOpcode(phoneVersion: 3), BLEConstants.authHelloEncrypted)
        XCTAssertEqual(BLEAuthPolicy.helloOpcode(phoneVersion: 4), BLEConstants.authHelloEncrypted)
        XCTAssertEqual(BLEAuthPolicy.helloOpcode(phoneVersion: 2), BLEConstants.authHello)
        XCTAssertNil(BLEAuthPolicy.helloOpcode(phoneVersion: 1))
        XCTAssertNil(BLEAuthPolicy.helloOpcode(phoneVersion: 0))
        XCTAssertNotEqual(BLEAuthPolicy.version(forHello: BLEConstants.authHello), BLEAuthPolicy.version(forHello: BLEConstants.authHelloEncrypted))
        XCTAssertNil(BLEAuthPolicy.version(forHello: 0x09))
    }

    func testVersionIsBoundIntoProofs() {
        let token = Data("token".utf8)
        let plain = BLEAuthPolicy.proof(label: "C", version: 2, token: token, clientNonce: macNonce, serverNonce: phoneNonce)
        let encrypted = BLEAuthPolicy.proof(label: "C", version: 3, token: token, clientNonce: macNonce, serverNonce: phoneNonce)
        XCTAssertNotEqual(plain, encrypted)
        XCTAssertEqual(encrypted.base64EncodedString(), "HbN43ooiAxamdhgpUinnuQ==")
    }

    func testOldPeerProofIsUnchanged() {
        let token = Data("token".utf8)
        let legacy = BLECipher.hmac(token, Data([UInt8(ascii: "C")]) + macNonce + phoneNonce).prefix(16)
        XCTAssertEqual(BLEAuthPolicy.proof(label: "C", version: 2, token: token, clientNonce: macNonce, serverNonce: phoneNonce), Data(legacy))
    }

    func testReconnectBackoffGrowsAndCaps() {
        XCTAssertEqual(BLEReconnect.delay(failures: 0), 3)
        XCTAssertEqual(BLEReconnect.delay(failures: 1), 3)
        XCTAssertEqual(BLEReconnect.delay(failures: 2), 6)
        XCTAssertEqual(BLEReconnect.delay(failures: 3), 12)
        XCTAssertEqual(BLEReconnect.delay(failures: 6), 60)
        XCTAssertEqual(BLEReconnect.delay(failures: 40), 60)
    }

    func testRequiredSubscriptionsMatchNotifyCharacteristics() {
        let notify = [BLEConstants.charAuthResult, BLEConstants.charBatteryLevel, BLEConstants.charMacControl, BLEConstants.charDeviceName,
                      BLEConstants.charNotificationData, BLEConstants.charNotificationDismissNotify, BLEConstants.charMediaState, BLEConstants.charClipboardDataNotify]
        XCTAssertEqual(Set(notify.map { $0.uuidString.lowercased() }), BLEReconnect.requiredNotifications)
    }

    private var allRequired: Set<String> {
        BLEReconnect.requiredNotifications.union([BLEConstants.charAuthToken.uuidString.lowercased()])
    }

    func testStaleErrorThenServicesModifiedThenSuccess() {
        let start = Date()
        var recovery = BLELinkRecovery()
        XCTAssertEqual(recovery.discovered(characteristics: allRequired, now: start), .wait)
        XCTAssertNil(recovery.staleSince)
        XCTAssertEqual(recovery.subscribed("A1520103-7461-4694-8146-2162624A682C"), .wait)
        XCTAssertEqual(recovery.markStale(now: start.addingTimeInterval(1)), .wait)
        XCTAssertEqual(recovery.check(now: start.addingTimeInterval(5)), .wait)
        recovery.newRound()
        _ = recovery.discovered(characteristics: allRequired)
        var last = BLELinkRecovery.Decision.wait
        for uuid in BLEReconnect.requiredNotifications { last = recovery.subscribed(uuid.uppercased()) }
        XCTAssertEqual(last, .startAuth)
    }

    func testStaleErrorWithoutNoticeDropsAfterGrace() {
        let start = Date()
        var recovery = BLELinkRecovery()
        _ = recovery.markStale(now: start)
        XCTAssertEqual(recovery.check(now: start.addingTimeInterval(BLELinkRecovery.staleGrace - 1)), .wait)
        if case .drop = recovery.check(now: start.addingTimeInterval(BLELinkRecovery.staleGrace)) {} else { XCTFail("expected drop") }
    }

    func testMissingCharacteristicsCountAsStale() {
        var recovery = BLELinkRecovery()
        var partial = allRequired
        partial.remove("a1520204-7461-4694-8146-2162624a682c")
        _ = recovery.discovered(characteristics: partial)
        XCTAssertNotNil(recovery.staleSince)
        for uuid in BLEReconnect.requiredNotifications { XCTAssertEqual(recovery.subscribed(uuid), .wait) }
    }

    func testAuthStartsOnceAndNotWhileStale() {
        var recovery = BLELinkRecovery()
        var decisions: [BLELinkRecovery.Decision] = []
        for uuid in BLEReconnect.requiredNotifications { decisions.append(recovery.subscribed(uuid)) }
        XCTAssertEqual(decisions.filter { $0 == .startAuth }.count, 1)
        XCTAssertEqual(recovery.subscribed("a1520103-7461-4694-8146-2162624a682c"), .wait)
        XCTAssertEqual(recovery.check(), .wait)
    }
}
