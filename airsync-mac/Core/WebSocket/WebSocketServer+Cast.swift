//
//  WebSocketServer+Cast.swift
//  airsync-mac
//
//  Routes the cast* messages from the phone to CastManager.
//

import Foundation
import CryptoKit
import Swifter

extension WebSocketServer {
    func handleCastMessage(_ message: Message) {
        let d = message.data.value as? [String: Any] ?? [:]
        switch message.type {
        case .castRequest: CastManager.shared.handleRequest(d)
        case .castKey: CastManager.shared.handleKeyFrameRequest()
        case .castInput: CastManager.shared.handleInput(d)
        case .castConfig: CastManager.shared.handleConfig(d)
        case .castSources: CastManager.shared.handleSources()
        case .castStop: CastManager.shared.stop(why: (d["why"] as? String) ?? "phone", notifyPhone: false)
        default: break   // castStart / castFrame / castState are Mac -> phone only
        }
    }
}

/// Every frame the server writes is several separate socket writes (header, then payload). Two threads writing at once interleave
/// those bytes and the phone sees a corrupt stream ("Server-sent frames must not be masked") and drops the connection.
/// So ALL writes to a session (text, ping, video, audio) take this one lock. It is separate from `WebSocketServer.lock` on purpose.
let socketWriteLock = NSLock()

extension WebSocketServer {
    /// Sends one binary frame to the phone: AES-GCM (nonce + ciphertext + tag, the same key and layout as the text messages, just not base64)
    /// as a WebSocket binary message. Without a session key it is sent as is, like the text path does. Returns false if there is no phone.
    @discardableResult
    func sendBinaryToFirstAvailable(_ plain: Data) -> Bool {
        lock.lock()
        guard let pId = primarySessionID,
              let session = activeSessions.first(where: { ObjectIdentifier($0) == pId }) else {
            lock.unlock()
            return false
        }
        let key = symmetricKey
        lock.unlock()                       // sealing and the (blocking) socket write happen outside the lock
        if let key = key {
            guard let sealed = try? AES.GCM.seal(plain, using: key), let combined = sealed.combined else { return false }
            socketWriteLock.lock(); session.writeBinary([UInt8](combined)); socketWriteLock.unlock()
        } else {
            socketWriteLock.lock(); session.writeBinary([UInt8](plain)); socketWriteLock.unlock()
        }
        return true
    }
}
