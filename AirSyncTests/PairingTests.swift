import XCTest

final class PairingTests: XCTestCase {

    private let key = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="

    private func query(_ text: String) -> [String: String] {
        let components = URLComponents(string: text)!
        return Dictionary(uniqueKeysWithValues: (components.percentEncodedQueryItems ?? []).map {
            ($0.name, $0.value!.removingPercentEncoding!)
        })
    }

    func testAcceptsOnlyThirtyTwoByteKeys() {
        XCTAssertEqual(pairingKeyData(key)?.count, 32)
        XCTAssertNil(pairingKeyData(""))
        XCTAssertNil(pairingKeyData("not base64!"))
        XCTAssertNil(pairingKeyData(Data(count: 16).base64EncodedString()))
        XCTAssertNil(pairingKeyData(Data(count: 33).base64EncodedString()))
    }

    func testLegacyFormatIsUnchangedForPlainNames() {
        XCTAssertEqual(
            PairingQR.text(format: .legacy, ip: "192.168.1.5", port: 6996, name: "MyMac", isPlus: true, key: key),
            "airsync://192.168.1.5:6996?name=MyMac?plus=true?key=\(key)"
        )
    }

    func testLegacyNameCannotBreakParams() {
        let text = PairingQR.text(format: .legacy, ip: "10.0.0.2", port: 6996, name: "Mac?plus=true?key=x & co", isPlus: false, key: key)
        XCTAssertEqual(text.components(separatedBy: "?").count, 4)
        XCTAssertTrue(text.hasSuffix("?plus=false?key=\(key)"))
    }

    func testV2RoundTripsUnicodeSeveralIpsAndBase64() {
        let name = "සමීරගේ Mac 🎉"
        let text = PairingQR.text(format: .v2, ip: "192.168.1.5,10.0.0.2", port: 6996, name: name, isPlus: true, key: key)
        XCTAssertTrue(text.hasPrefix("airsync://pair?v=2&"))
        let params = query(text)
        XCTAssertEqual(params["v"], "2")
        XCTAssertEqual(params["ip"], "192.168.1.5,10.0.0.2")
        XCTAssertEqual(params["port"], "6996")
        XCTAssertEqual(params["name"], name)
        XCTAssertEqual(params["plus"], "true")
        XCTAssertEqual(params["key"], key)
        XCTAssertFalse(text.contains("+"))
    }

    func testCurrentFormatIsLegacyForReleasedPhones() {
        XCTAssertEqual(PairingQR.current, .legacy)
    }
}
