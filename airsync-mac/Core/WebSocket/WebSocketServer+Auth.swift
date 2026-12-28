//
//  WebSocketServer+Auth.swift
//  airsync-mac
//

import Foundation
import Swifter

extension WebSocketServer {

    func receive(_ data: Data, from session: WebSocketSession) {
        let message: Message
        do {
            message = try jsonDecoder.decode(Message.self, from: data)
        } catch {
            print("[websocket] JSON decode failed: \(error)")
            return
        }
        if message.type == .unknown {
            print("[websocket] Ignoring unknown message type: \(message.rawType.prefix(64))")
            return
        }
        if message.type == .pong { return }
        // Pong / keepalive check
        if message.type == .status,
           let dict = message.data.value as? [String: Any],
           (dict["type"] as? String) == "pong" {
            return
        }

        switch message.type {
        case .authHello:
            answerHello(message, from: session)
            return
        case .authResponse:
            verifyResponse(message, from: session)
            return
        case .authChallenge:
            return
        default:
            break
        }

        lock.lock()
        let decision = updateAuth(for: session) { $0.receive(data) }
        lock.unlock()

        switch decision {
        case .hold:
            return
        case .close(let reason):
            closeUnauthenticated(session, reason: reason)
        default:
            deliver(message, from: session)
        }
    }

    private func deliver(_ message: Message, from session: WebSocketSession) {
        if message.type == .ack {
            lock.lock()
            if currentAuth(for: session)?.phase == .authenticated,
               let id = (message.data.value as? [String: Any])?["id"] as? String {
                outbox.ack(id)
            }
            lock.unlock()
            return
        }
        if [.notification, .notificationUpdate, .clipboardUpdate].contains(message.type),
           let id = message.id, Outbox.isValidId(id) {
            lock.lock()
            let tracked = currentAuth(for: session)?.phase == .authenticated
            let first = !tracked || recentIds.firstSighting(id)
            if tracked && !first { writeSealed(Outbox.ackJSON(id), to: session) }
            lock.unlock()
            guard first else { return }
            if tracked {
                DispatchQueue.main.async {
                    self.handleMessage(message, session: session)
                    self.lock.lock()
                    if self.activeSessions.contains(where: { $0 === session }) {
                        self.writeSealed(Outbox.ackJSON(id), to: session)
                    }
                    self.lock.unlock()
                }
                return
            }
        }
        if message.type == .device {
            let dict = message.data.value as? [String: Any]
            let deviceId = dict?["id"] as? String
            lock.lock()
            let auth = currentAuth(for: session)
            let allowed = auth?.allowsDevice(
                version: message.v,
                deviceId: deviceId,
                isPrimary: ObjectIdentifier(session) == primarySessionID,
                knownIds: authenticatedDevices.ids
            ) ?? false
            lock.unlock()
            guard allowed else {
                closeUnauthenticated(session, reason: "device without authentication")
                return
            }
            if auth?.phase == .authenticated, let deviceId {
                authenticatedDevices.insert(deviceId)
            }
        }
        DispatchQueue.main.async { self.handleMessage(message, session: session) }
    }

    private func answerHello(_ message: Message, from session: WebSocketSession) {
        let clientNonce = AuthProof.decode((message.data.value as? [String: Any])?["clientNonce"])
        lock.lock()
        let key = symmetricKey
        let decision = updateAuth(for: session) { $0.hello(clientNonce: clientNonce, key: key) }
        if case .challenge(let serverNonce, let proof) = decision {
            let payload: [String: Any] = [
                "type": "authChallenge",
                "data": ["serverNonce": serverNonce.base64EncodedString(), "proof": proof.base64EncodedString()]
            ]
            if let json = try? JSONSerialization.data(withJSONObject: payload) {
                writeSealed(json, to: session)
            }
        }
        lock.unlock()

        switch decision {
        case .challenge:
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + SessionAuth.timeout) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let expired = self.sessionAuth[ObjectIdentifier(session)].map { $0.session === session && $0.auth.isExpired() } ?? false
                self.lock.unlock()
                if expired { self.closeUnauthenticated(session, reason: "authentication timed out") }
            }
        case .close(let reason):
            closeUnauthenticated(session, reason: reason)
        default:
            break
        }
    }

    private func verifyResponse(_ message: Message, from session: WebSocketSession) {
        let proof = AuthProof.decode((message.data.value as? [String: Any])?["proof"])
        lock.lock()
        let key = symmetricKey
        let decision = updateAuth(for: session) { $0.response(proof: proof, key: key) }
        lock.unlock()

        switch decision {
        case .authenticated(let held):
            print("[websocket] Session \(ObjectIdentifier(session)) authenticated")
            for data in held {
                if let message = try? jsonDecoder.decode(Message.self, from: data) {
                    deliver(message, from: session)
                }
            }
        case .close(let reason):
            closeUnauthenticated(session, reason: reason)
        default:
            break
        }
    }

    func primaryIsAuthenticated() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let primary = activeSessions.first(where: { ObjectIdentifier($0) == primarySessionID }) else { return false }
        return currentAuth(for: primary)?.phase == .authenticated
    }

    private func currentAuth(for session: WebSocketSession) -> SessionAuth? {
        guard let entry = sessionAuth[ObjectIdentifier(session)], entry.session === session else { return nil }
        return entry.auth
    }

    private func updateAuth(for session: WebSocketSession, _ change: (inout SessionAuth) -> SessionAuth.Decision) -> SessionAuth.Decision {
        guard var auth = currentAuth(for: session) else { return .close("session is not tracked") }
        let decision = change(&auth)
        sessionAuth[ObjectIdentifier(session)] = (session, auth)
        return decision
    }

    private func closeUnauthenticated(_ session: WebSocketSession, reason: String) {
        lock.lock()
        if ObjectIdentifier(session) == primarySessionID {
            lock.unlock()
            print("[websocket] Ignoring message from primary session: \(reason)")
            return
        }
        if sessionAuth[ObjectIdentifier(session)]?.session === session {
            sessionAuth.removeValue(forKey: ObjectIdentifier(session))
        }
        lock.unlock()
        print("[websocket] Closing session \(ObjectIdentifier(session)): \(reason)")
        DispatchQueue.global(qos: .utility).async { session.socket.close() }
    }
}
