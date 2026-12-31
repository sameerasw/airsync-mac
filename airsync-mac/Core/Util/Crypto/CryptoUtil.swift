//
//  CryptoUtil.swift
//  AirSync
//
//  Created by Sameera Sandakelum on 2025-08-08.
//

import CryptoKit
import SwiftUI

func generateSymmetricKey() -> String {
    let key = SymmetricKey(size: .bits256)
    let keyData = key.withUnsafeBytes { Data($0) }
    return keyData.base64EncodedString()
}

func pairingKeyData(_ base64: String) -> Data? {
    guard let data = Data(base64Encoded: base64), data.count == 32 else { return nil }
    return data
}

func encryptMessage(_ message: String, using key: SymmetricKey) -> String? {
    return encryptData(Data(message.utf8), using: key)
}

func encryptData(_ data: Data, using key: SymmetricKey) -> String? {
    do {
        let sealed = try AES.GCM.seal(data, using: key)
        let combined = sealed.combined! // nonce + ciphertext + tag
        return combined.base64EncodedString()
    } catch {
        print("[crypto-util] Encryption failed: \(error)")
        return nil
    }
}

func decryptMessage(_ base64: String, using key: SymmetricKey) -> String? {
    guard let data = decryptMessageToData(base64, using: key) else { return nil }
    return String(data: data, encoding: .utf8)
}

func decryptMessageToData(_ base64: String, using key: SymmetricKey) -> Data? {
    guard let combinedData = Data(base64Encoded: base64) else { return nil }
    do {
        let sealedBox = try AES.GCM.SealedBox(combined: combinedData)
        return try AES.GCM.open(sealedBox, using: key)
    } catch {
        print("[crypto-util] Decryption failed: \(error)")
        return nil
    }
}

func sha256(_ input: String) -> String {
    let data = Data(input.utf8)
    let hash = SHA256.hash(data: data)
    return hash.compactMap { String(format: "%02x", $0) }.joined()
}

/// Remembers the AES-GCM nonces of recently accepted messages, so a captured message replayed later is dropped.
final class ReplayGuard {
    static let shared = ReplayGuard()

    private let lock = NSLock()
    private var seen = Set<Data>()
    private var ring: [Data?]
    private var next = 0

    init(capacity: Int = 4096) {
        ring = Array(repeating: nil, count: capacity)
    }

    /// The 12-byte nonce at the start of a base64 "nonce + ciphertext + tag" message.
    static func nonce(ofBase64 message: String) -> Data? {
        guard let combined = Data(base64Encoded: message), combined.count > 12 else { return nil }
        return combined.prefix(12)
    }

    /// False if this nonce was already accepted.
    func firstSighting(of nonce: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if seen.contains(nonce) { return false }
        if let old = ring[next] { seen.remove(old) }
        ring[next] = nonce
        seen.insert(nonce)
        next = (next + 1) % ring.count
        return true
    }
}
