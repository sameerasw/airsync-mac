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
        case authenticated(held: [Data])
        case hold
        case pass
        case close(String)
    }

    static let timeout: TimeInterval = 5
    static let maxHeldCount = 64
    static let maxHeldBytes = 16 * 1024 * 1024

    private(set) var phase: Phase = .open
    private var clientNonce = Data()
    private var serverNonce = Data()
    private var challengedAt = Date.distantPast
    private var held: [Data] = []
    private var heldBytes = 0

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
        let released = held
        held = []
        heldBytes = 0
        return .authenticated(held: released)
    }

    mutating func receive(_ message: Data) -> Decision {
        guard phase == .challenged else { return .pass }
        guard held.count < Self.maxHeldCount, heldBytes + message.count <= Self.maxHeldBytes else {
            return .close("too much data before authentication")
        }
        held.append(message)
        heldBytes += message.count
        return .hold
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
