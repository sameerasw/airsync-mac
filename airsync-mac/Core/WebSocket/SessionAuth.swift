//
//  SessionAuth.swift
//  airsync-mac
//

import CryptoKit
import Foundation

nonisolated struct SessionAuth {
    enum Phase: Equatable {
        case open
        case challenged
        case authenticated
    }

    enum Decision: Equatable {
        case challenge(serverNonce: Data, proof: Data)
        case authenticated
        case drop
        case pass
        case close(String)
    }

    static let timeout: TimeInterval = 5

    private(set) var phase: Phase = .open
    private var clientNonce = Data()
    private var serverNonce = Data()
    private var challengedAt = Date.distantPast
    private(set) var clientSid: String?
    private(set) var serverSid: String?
    private var outSeq: Int64 = 0
    private var lastInSeq: Int64 = 0

    mutating func hello(clientNonce: Data?, key: SymmetricKey?, serverNonce: Data = AuthProof.nonce(), now: Date = Date()) -> Decision {
        guard phase == .open else { return .close("duplicate authHello") }
        guard let key, let clientNonce, clientNonce.count == AuthProof.nonceSize,
              serverNonce.count == AuthProof.nonceSize else { return .close("bad authHello") }
        phase = .challenged
        self.clientNonce = clientNonce
        self.serverNonce = serverNonce
        challengedAt = now
        return .challenge(serverNonce: serverNonce, proof: AuthProof.serverProof(key: key, clientNonce: clientNonce, serverNonce: serverNonce))
    }

    mutating func response(proof: Data?, key: SymmetricKey?) -> Decision {
        guard phase == .challenged else { return .close("authResponse without challenge") }
        guard let key, let proof,
              AuthProof.isValidClientProof(proof, key: key, clientNonce: clientNonce, serverNonce: serverNonce) else {
            return .close("bad authResponse")
        }
        phase = .authenticated
        clientSid = AuthProof.sessionId(.client, key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        serverSid = AuthProof.sessionId(.server, key: key, clientNonce: clientNonce, serverNonce: serverNonce)
        return .authenticated
    }

    func receive(type: MessageType) -> Decision {
        phase == .challenged && type != .authResponse ? .drop : .pass
    }

    mutating func nextSeq() -> Int64? {
        guard phase == .authenticated else { return nil }
        outSeq += 1
        return outSeq
    }

    mutating func acceptSequence(sid: String?, seq: Int64?) -> String? {
        guard phase == .authenticated else { return nil }
        guard let sid, let seq else { return "missing sid or seq" }
        guard sid == clientSid else { return "wrong sid" }
        guard seq > lastInSeq else { return "stale seq" }
        lastInSeq = seq
        return nil
    }

    func isExpired(now: Date = Date()) -> Bool {
        phase == .challenged && now.timeIntervalSince(challengedAt) >= Self.timeout
    }

    func allowsDevice(version: Int?, deviceId: String?, isPrimary: Bool, knownIds: Set<String>) -> Bool {
        if phase == .authenticated || isPrimary { return true }
        if let version, version >= 2 { return false }
        if let deviceId, !deviceId.isEmpty, knownIds.contains(deviceId) { return false }
        return true
    }
}

nonisolated struct AuthenticatedDevices {
    private let defaults: UserDefaults
    private let key = "authenticatedDeviceIds"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var ids: Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    func insert(_ id: String) {
        guard !id.isEmpty, !ids.contains(id) else { return }
        defaults.set(Array(ids.union([id])).sorted(), forKey: key)
    }

    func removeAll() {
        defaults.removeObject(forKey: key)
    }
}
