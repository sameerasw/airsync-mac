import CryptoKit
import XCTest

final class CryptoUtilTests: XCTestCase {

    private let key = SymmetricKey(data: Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=")!)
    private let vector = "AAECAwQFBgcICQoLPCCiYrWA4CGvMf7l1stUT+e381XSQSQBRcJWNK67P8odyRJJDOExQv4="
    private let vectorPlain = #"{"type":"ping","data":{}}"#

    private func flipped(_ message: String, at index: Int) -> String {
        var bytes = Data(base64Encoded: message)!
        bytes[index] ^= 0x01
        return bytes.base64EncodedString()
    }

    func testDecryptsKnownVector() {
        XCTAssertEqual(decryptMessage(vector, using: key), vectorPlain)
    }

    func testRoundTripsUnicode() throws {
        let text = #"{"type":"notification","data":{"title":"ආයුබෝවන් 👋","body":"🎉 ok"}}"#
        let enc = try XCTUnwrap(encryptMessage(text, using: key))
        XCTAssertEqual(decryptMessage(enc, using: key), text)
    }

    func testEncryptedLayoutIsNonceCiphertextTag() throws {
        let enc = try XCTUnwrap(encryptMessage(vectorPlain, using: key))
        XCTAssertEqual(Data(base64Encoded: enc)?.count, 12 + vectorPlain.utf8.count + 16)
        XCTAssertFalse(enc.contains("\n"))
    }

    func testRejectsTamperedNonce() {
        XCTAssertNil(decryptMessage(flipped(vector, at: 0), using: key))
    }

    func testRejectsTamperedCiphertext() {
        XCTAssertNil(decryptMessage(flipped(vector, at: 12), using: key))
    }

    func testRejectsTamperedTag() {
        let size = Data(base64Encoded: vector)!.count
        XCTAssertNil(decryptMessage(flipped(vector, at: size - 1), using: key))
    }

    func testRejectsWrongKey() {
        let other = SymmetricKey(data: Data((1...32).map { UInt8($0) }))
        XCTAssertNil(decryptMessage(vector, using: other))
    }

    func testUsesFreshNonceEachTime() {
        XCTAssertNotEqual(encryptMessage(vectorPlain, using: key), encryptMessage(vectorPlain, using: key))
    }

    func testRejectsMalformedInput() {
        let short = Data(count: 20).base64EncodedString()
        for input in ["", "not base64!", "AAAA", short, String(vector.dropLast(4))] {
            XCTAssertNil(decryptMessage(input, using: key), input)
        }
    }
}
