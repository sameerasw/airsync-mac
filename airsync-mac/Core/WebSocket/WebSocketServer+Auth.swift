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
            lock.lock()
            let authenticated = currentAuth(for: session)?.phase == .authenticated
            lock.unlock()
            if !authenticated { touch(session) }
            print("[websocket] JSON decode failed: \(error)")
            return
        }

        lock.lock()
        var rejection: String?
        var gate = SessionAuth.Decision.pass
        if var auth = currentAuth(for: session) {
            rejection = auth.acceptSequence(sid: message.sid, seq: message.seq)
            gate = auth.receive(type: message.type)
            sessionAuth[ObjectIdentifier(session)] = (session, auth)
        }
        lock.unlock()
        if let rejection {
            print("[websocket] Dropping \(message.rawType.prefix(64)): \(rejection)")
            return
        }
        if gate == .drop { return }
        touch(session)
        recordTiming(message, size: data.count)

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
        let tracked = currentAuth(for: session) != nil
        lock.unlock()
        if tracked {
            deliver(message, from: session)
        } else {
            closeUnauthenticated(session, reason: "session is not tracked")
        }
    }

    private func recordTiming(_ message: Message, size: Int) {
        let timing = TimingLog.shared
        guard timing.enabled else { return }
        let dict = message.data.value as? [String: Any]
        switch message.type {
        case .pong:
            let received = Int64(Date().timeIntervalSince1970 * 1000)
            if let t1 = (dict?["t1"] as? NSNumber)?.int64Value,
               let t2 = (dict?["t2"] as? NSNumber)?.int64Value,
               let t3 = (dict?["t3"] as? NSNumber)?.int64Value,
               let sample = ClockOffset.compute(t1: t1, t2: t2, t3: t3, t4: received) {
                timing.clock(offsetMs: sample.offsetMs, rttMs: sample.rttMs)
            }
        case .notification:
            timing.event("t2", type: "notification", direction: "phone_to_mac", transport: "wifi", envelopeId: message.id, size: size)
            if let nid = dict?["id"] as? String { timing.bindNotification(nid, envelopeId: message.id) }
        case .clipboardUpdate:
            timing.event("t2", type: "clipboard", direction: "phone_to_mac", transport: "wifi", envelopeId: message.id, size: size)
        default:
            break
        }
    }

    private func touch(_ session: WebSocketSession) {
        lock.lock()
        lastActivity[ObjectIdentifier(session)] = Date()
        lock.unlock()
        DispatchQueue.main.async {
            if AppState.shared.isConnectionWeak {
                AppState.shared.isConnectionWeak = false
            }
        }
    }

    func nextSequence(for session: WebSocketSession) -> (sid: String, seq: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        guard var auth = currentAuth(for: session), let sid = auth.serverSid, let seq = auth.nextSeq() else { return nil }
        sessionAuth[ObjectIdentifier(session)] = (session, auth)
        return (sid, seq)
    }

    private func deliver(_ message: Message, from session: WebSocketSession) {
        if message.type == .ack {
            lock.lock()
            if currentAuth(for: session)?.phase == .authenticated,
               let id = (message.data.value as? [String: Any])?["id"] as? String {
                outbox.ack(id)
                TimingLog.shared.event("ack", type: "", direction: "mac_to_phone", transport: "wifi", envelopeId: id)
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
        case .authenticated:
            print("[websocket] Session \(ObjectIdentifier(session)) authenticated")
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
