//
//  AuthProof.swift
//  airsync-mac
//

import CryptoKit
import Foundation

nonisolated enum AuthProof {
    static let nonceSize = 32

    private static let authLabel = Data("airsync/v2/auth".utf8)
    private static let serverLabel = Data("airsync/v2/server".utf8)
    private static let clientLabel = Data("airsync/v2/client".utf8)

    enum Direction: String {
        case client
        case server
    }

    static func nonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func decode(_ base64: Any?) -> Data? {
        guard let string = base64 as? String,
              let data = Data(base64Encoded: string),
              data.count == nonceSize else { return nil }
        return data
    }

    static func authKey(from key: SymmetricKey) -> SymmetricKey {
        SymmetricKey(data: Data(HMAC<SHA256>.authenticationCode(for: authLabel, using: key)))
    }

    static func serverProof(key: SymmetricKey, clientNonce: Data, serverNonce: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: serverLabel + clientNonce + serverNonce, using: authKey(from: key)))
    }

    static func clientProof(key: SymmetricKey, clientNonce: Data, serverNonce: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: clientLabel + clientNonce + serverNonce, using: authKey(from: key)))
    }

    static func sessionId(_ direction: Direction, key: SymmetricKey, clientNonce: Data, serverNonce: Data) -> String {
        let label = Data("airsync/v2/session/\(direction.rawValue)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: label + clientNonce + serverNonce, using: authKey(from: key))
        return Data(mac).prefix(16).base64EncodedString()
    }

    static func isValidClientProof(_ proof: Data, key: SymmetricKey, clientNonce: Data, serverNonce: Data) -> Bool {
        guard proof.count == nonceSize, clientNonce.count == nonceSize, serverNonce.count == nonceSize else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: clientLabel + clientNonce + serverNonce, using: authKey(from: key))
    }
}
