import XCTest

final class TimingRecorderTests: XCTestCase {

    private let envelope = "3f2b8c1e-9a4d-4e7b-8c21-5d6f0a1b2c3d"

    private func recorder(max: Int = 100) -> TimingRecorder {
        TimingRecorder(device: "mac", maxRows: max, wallClock: { 1_000 }, monoClock: { 50 })
    }

    func testOffRecordsNothing() {
        let recorder = recorder()
        recorder.record(event: "t2", type: "notification", direction: "phone_to_mac", transport: "wifi", envelopeId: envelope)
        XCTAssertTrue(recorder.drain().isEmpty)
    }

    func testWritesOneRowPerEvent() {
        let recorder = recorder()
        recorder.start(label: "bench 1")
        recorder.record(event: "t2", type: "notification", direction: "phone_to_mac", transport: "wifi", envelopeId: envelope, size: 120)
        XCTAssertEqual(recorder.drain(), ["bench_1,mac,t2,\(envelope),,notification,phone_to_mac,wifi,120,0,,1000,50,,"])
        XCTAssertEqual(TimingRecorder.header.split(separator: ",").count, 15)
    }

    func testNeverWritesFreeText() {
        let marker = "SECRET-MARKER ආයුබෝවන් 🎉 Mom +94771234567 com.whatsapp 192.168.1.5"
        let recorder = recorder()
        recorder.start(label: "run-1")
        recorder.record(event: marker, type: marker, direction: marker, transport: marker, envelopeId: marker, bleKey: marker)
        recorder.record(event: "t3", type: "notification", direction: "phone_to_mac", transport: "wifi", envelopeId: "a\"b,c", bleKey: "ZZ:1")
        let output = recorder.drain().joined(separator: "\n")
        for fragment in ["SECRET", "MARKER", "ආයුබෝවන්", "🎉", "Mom", "+94771234567", "whatsapp", "192.168.1.5", "\"", "ZZ"] {
            XCTAssertFalse(output.contains(fragment), fragment)
        }
    }

    func testEscapesCsv() {
        XCTAssertEqual(TimingRecorder.escape("plain"), "plain")
        XCTAssertEqual(TimingRecorder.escape("a,b"), "\"a,b\"")
        XCTAssertEqual(TimingRecorder.escape("say \"hi\""), "\"say \"\"hi\"\"\"")
        XCTAssertEqual(TimingRecorder.escape("line\nbreak"), "\"line\nbreak\"")
    }

    func testBoundsAndStop() {
        let recorder = recorder(max: 3)
        recorder.start(label: "r")
        for _ in 0..<5 { recorder.record(event: "t1", type: "clipboard", direction: "mac_to_phone", transport: "ble", bleKey: "619115e3:7") }
        XCTAssertEqual(recorder.drain().count, 3)
        XCTAssertEqual(recorder.dropped, 2)
        recorder.stop()
        XCTAssertFalse(recorder.enabled)
    }

    func testClockRowFormat() {
        let recorder = recorder()
        recorder.start(label: "r")
        recorder.record(event: "clock", type: "ping", direction: "mac_to_phone", transport: "wifi", offsetMs: -12.5, rttMs: 3.25)
        XCTAssertTrue(recorder.drain()[0].hasSuffix(",-12.500,3.250"))
    }

    func testClockOffsetMaths() {
        XCTAssertEqual(ClockOffset.compute(t1: 1000, t2: 1510, t3: 1512, t4: 1022), ClockOffset.Sample(offsetMs: 500, rttMs: 20))
        XCTAssertEqual(ClockOffset.compute(t1: 1000, t2: 990, t3: 991, t4: 1011), ClockOffset.Sample(offsetMs: -15, rttMs: 10))
        XCTAssertNil(ClockOffset.compute(t1: 1000, t2: 1010, t3: 1005, t4: 1020))
        XCTAssertNil(ClockOffset.compute(t1: 1000, t2: 1010, t3: 1035, t4: 1020))
        XCTAssertEqual(ClockOffset.compute(t1: 1000, t2: 1010, t3: 1030, t4: 1020)?.rttMs, 0)
    }

    func testBleTraceLabelMatchesPhone() {
        let cipher = BLECipher(pairingKey: Data(0..<32), macNonce: Data(base64Encoded: "ICEiIyQlJicoKSorLC0uLw==")!,
                               phoneNonce: Data(base64Encoded: "QEFCQ0RFRkdISUpLTE1OTw==")!)
        XCTAssertEqual(cipher.traceLabel, "619115e3")
        let frame = cipher.seal(Data("x".utf8), characteristic: "a")!
        XCTAssertEqual(BLECipher.seq(of: frame), 1)
        XCTAssertTrue(TimingRecorder.isBleKey("\(cipher.traceLabel):1"))
    }

    func testClockProbeRoundTrip() {
        XCTAssertEqual(ClockProbe.request(t1: 1000), "clock|1000")
        let reply = ClockProbe.parseReply("clock|1000|1530|1532")
        XCTAssertEqual(reply?.t1, 1000)
        XCTAssertEqual(reply?.t2, 1530)
        XCTAssertEqual(reply?.t3, 1532)
        XCTAssertNil(ClockProbe.parseReply("clock|1000"))
        XCTAssertNil(ClockProbe.parseReply("clock|a|b|c"))
        XCTAssertNil(ClockProbe.parseReply("remote|manual_disconnect"))
    }

    func testBleClockRowUsesBleTransport() {
        let recorder = recorder()
        recorder.start(label: "r")
        recorder.record(event: "clock", type: "ping", direction: "mac_to_phone", transport: "ble", offsetMs: 512, rttMs: 30)
        XCTAssertEqual(recorder.drain(), ["r,mac,clock,,,ping,mac_to_phone,ble,0,0,,1000,50,512.000,30.000"])
    }

    func testSequenceColumn() {
        let recorder = recorder()
        recorder.start(label: "r")
        recorder.record(event: "gen", type: "clipboard", direction: "mac_to_phone", transport: "", size: 64, seq: 3)
        XCTAssertEqual(recorder.drain(), ["r,mac,gen,,,clipboard,mac_to_phone,,64,0,3,1000,50,,"])
    }

    func testClipboardTestPlan() {
        XCTAssertTrue(ClipboardTestPlan().valid)
        XCTAssertFalse(ClipboardTestPlan(count: 0).valid)
        XCTAssertFalse(ClipboardTestPlan(count: 501).valid)
        XCTAssertFalse(ClipboardTestPlan(intervalMs: 2_500).valid)
        XCTAssertFalse(ClipboardTestPlan(intervalMs: 4_000, jitterMs: 2_500).valid)
        XCTAssertFalse(ClipboardTestPlan(sizeBytes: 100).valid)
        XCTAssertEqual(ClipboardTestPlan(intervalMs: 4_000, sizeBytes: 256).label, "test-clipboard-256b-4000ms")
        for size in ClipboardTestPlan.sizes {
            let text = ClipboardTestPlan.text(seq: 7, sizeBytes: size)
            XCTAssertEqual(text.utf8.count, size)
            XCTAssertTrue(text.hasPrefix("AirSync timing test 0007 "))
        }
        var generator = SystemRandomNumberGenerator()
        let delays = ClipboardTestPlan(count: 50, intervalMs: 4_000, jitterMs: 400, startDelayMs: 1_000).delays(using: &generator)
        XCTAssertEqual(delays.first, 1_000)
        XCTAssertTrue(delays.dropFirst().allSatisfy { (3_600...4_400).contains($0) })
    }

}
