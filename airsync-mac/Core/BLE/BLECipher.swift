//
//  BLECipher.swift
//  airsync-mac
//

import CoreBluetooth
import CryptoKit
import Foundation

nonisolated final class BLECipher {
    static let version: UInt8 = 0x01
    static let overhead = 1 + 8 + 16

    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    let traceLabel: String
    private let lock = NSLock()
    private var sendSeq: UInt64 = 0
    private var lastAccepted: [String: UInt64] = [:]

    init(pairingKey: Data, macNonce: Data, phoneNonce: Data, isMac: Bool = true) {
        let root = SymmetricKey(data: Self.hmac(pairingKey, Data("airsync/v2/ble".utf8)))
        let phoneKey = SymmetricKey(data: Self.hmac(root, Data("airsync/v2/ble/phone".utf8) + macNonce + phoneNonce))
        let macKey = SymmetricKey(data: Self.hmac(root, Data("airsync/v2/ble/mac".utf8) + macNonce + phoneNonce))
        sendKey = isMac ? macKey : phoneKey
        receiveKey = isMac ? phoneKey : macKey
        traceLabel = Self.hmac(phoneKey, Data("airsync/v2/ble/trace".utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func seq(of frame: Data) -> UInt64 {
        Data(frame).dropFirst().prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }

    func seal(_ plain: Data, characteristic: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        sendSeq += 1
        return Self.seal(plain, key: sendKey, seq: sendSeq, characteristic: characteristic)
    }

    func open(_ frame: Data, characteristic: String) -> Data? {
        let frame = Data(frame)
        guard frame.count >= Self.overhead, frame[0] == Self.version else { return nil }
        let seq = frame[1..<9].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let id = characteristic.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard seq > lastAccepted[id, default: 0],
              let box = try? AES.GCM.SealedBox(nonce: Self.nonce(seq), ciphertext: frame[9..<(frame.count - 16)], tag: frame[(frame.count - 16)...]),
              let plain = try? AES.GCM.open(box, using: receiveKey, authenticating: Data(id.utf8)) else { return nil }
        lastAccepted[id] = seq
        return plain
    }

    static func seal(_ plain: Data, key: SymmetricKey, seq: UInt64, characteristic: String) -> Data? {
        guard let box = try? AES.GCM.seal(plain, using: key, nonce: nonce(seq), authenticating: Data(characteristic.lowercased().utf8)) else { return nil }
        var frame = Data([version])
        frame.append(seqBytes(seq))
        frame.append(box.ciphertext)
        frame.append(box.tag)
        return frame
    }

    static func hmac(_ key: Data, _ data: Data) -> Data {
        hmac(SymmetricKey(data: key), data)
    }

    static func hmac(_ key: SymmetricKey, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

    private static func seqBytes(_ seq: UInt64) -> Data {
        withUnsafeBytes(of: seq.bigEndian) { Data($0) }
    }

    private static func nonce(_ seq: UInt64) -> AES.GCM.Nonce {
        try! AES.GCM.Nonce(data: Data(count: 4) + seqBytes(seq))
    }
}

nonisolated enum BLEAuthPolicy {
    static let plainVersion = 2
    static let encryptedVersion = 3

    static func helloOpcode(phoneVersion: Int) -> UInt8? {
        if phoneVersion >= encryptedVersion { return BLEConstants.authHelloEncrypted }
        if phoneVersion >= plainVersion { return BLEConstants.authHello }
        return nil
    }

    static func version(forHello opcode: UInt8) -> Int? {
        switch opcode {
        case BLEConstants.authHello: return plainVersion
        case BLEConstants.authHelloEncrypted: return encryptedVersion
        default: return nil
        }
    }

    static func proof(label: Character, version: Int, token: Data, clientNonce: Data, serverNonce: Data) -> Data {
        var message = Data(label.asciiValue.map { [$0] } ?? [])
        if version >= encryptedVersion { message.append(UInt8(version)) }
        message.append(clientNonce)
        message.append(serverNonce)
        return Data(BLECipher.hmac(token, message).prefix(BLEConstants.authProofBytes))
    }
}

nonisolated struct BLEFrameReassembler {
    private var chunks: [Int: Data] = [:]
    private var total = -1

    mutating func add(_ packet: Data) -> Data? {
        let packet = Data(packet)
        guard packet.count >= BLEConstants.chunkHeaderSize else { return nil }
        let index = Int(packet[0]) << 8 | Int(packet[1])
        let count = Int(packet[2]) << 8 | Int(packet[3])
        guard count > 0, index < count else { return nil }
        if index == 0 || count != total {
            chunks.removeAll()
            total = count
        }
        chunks[index] = packet.subdata(in: BLEConstants.chunkHeaderSize..<packet.count)
        guard chunks.count == total else { return nil }
        var out = Data()
        for i in 0..<total { out.append(chunks[i]!) }
        chunks.removeAll()
        total = -1
        return out
    }

    static func split(_ data: Data, maxValueLength: Int) -> [Data] {
        let room = maxValueLength - BLEConstants.chunkHeaderSize
        guard room > 0 else { return [] }
        let count = max(1, (data.count + room - 1) / room)
        guard count <= 0xFFFF else { return [] }
        return (0..<count).map { i in
            var chunk = Data([UInt8(i >> 8), UInt8(i & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF)])
            let start = data.startIndex + i * room
            chunk.append(data[start..<min(start + room, data.endIndex)])
            return chunk
        }
    }
}

nonisolated enum BLEReconnect {
    static let requiredNotifications: Set<String> = [
        "a1520103-7461-4694-8146-2162624a682c",
        "a1520104-7461-4694-8146-2162624a682c",
        "a1520107-7461-4694-8146-2162624a682c",
        "a1520108-7461-4694-8146-2162624a682c",
        "a1520201-7461-4694-8146-2162624a682c",
        "a1520204-7461-4694-8146-2162624a682c",
        "a1520301-7461-4694-8146-2162624a682c",
        "a1520401-7461-4694-8146-2162624a682c"
    ]

    static func delay(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 3 }
        return min(60, 3 * pow(2, Double(min(failures, 6) - 1)))
    }
}

nonisolated struct BLELinkRecovery {
    enum Decision: Equatable {
        case wait
        case startAuth
        case drop(String)
    }

    static let staleGrace: TimeInterval = 12

    private(set) var staleSince: Date?
    private(set) var subscribed: Set<String> = []
    private(set) var authStarted = false

    mutating func newRound() {
        staleSince = nil
        subscribed.removeAll()
        authStarted = false
    }

    mutating func markStale(now: Date = Date()) -> Decision {
        if staleSince == nil { staleSince = now }
        return .wait
    }

    mutating func discovered(characteristics: Set<String>, now: Date = Date()) -> Decision {
        BLEReconnect.requiredNotifications.isSubset(of: characteristics) && characteristics.contains(BLEConstants.charAuthToken.uuidString.lowercased())
            ? .wait : markStale(now: now)
    }

    mutating func subscribed(_ uuid: String) -> Decision {
        subscribed.insert(uuid.lowercased())
        guard staleSince == nil, !authStarted, BLEReconnect.requiredNotifications.isSubset(of: subscribed) else { return .wait }
        authStarted = true
        return .startAuth
    }

    func check(now: Date = Date()) -> Decision {
        guard let staleSince else { return .wait }
        return now.timeIntervalSince(staleSince) >= Self.staleGrace ? .drop("stale handles, no service change from the phone") : .wait
    }
}
