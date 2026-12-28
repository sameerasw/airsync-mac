//
//  WebSocketServer+Ping.swift
//  airsync-mac
//

import Foundation
import Swifter

extension WebSocketServer {
    
    // MARK: - Heartbeat / Ping
    
    func startPing() {
        DispatchQueue.main.async {
            self.stopPing()
            self.lock.lock()
            let interval = self.pingInterval
            self.lock.unlock()
            
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                self?.performPing()
            }
            timer.tolerance = 0.5
            self.lock.lock()
            self.pingTimer = timer
            self.lock.unlock()
        }
    }
    
    func stopPing() {
        self.lock.lock()
        let timer = pingTimer
        pingTimer = nil
        self.lock.unlock()
        // A timer has to be invalidated on the thread it was scheduled on
        if Thread.isMainThread {
            timer?.invalidate()
        } else {
            DispatchQueue.main.async { timer?.invalidate() }
        }
    }
    
    /// Performs a session health check.
    /// Identifies and forcibly disconnects stale sessions that have exceeded the activity timeout.
    /// Only the *primary* session going stale triggers a full server restart. Non-primary zombie
    /// sessions are force-closed silently to avoid cascading restarts.
    func performPing() {
        self.lock.lock()
        let sessions = activeSessions
        let timeout = self.activityTimeout
        let key = self.symmetricKey
        let primary = self.primarySessionID
        self.lock.unlock()
        
        if sessions.isEmpty { return }
        
        let now = Date()
        
        // We use a local copy of sessions to avoid prolonged locking during network I/O
        for session in sessions {
            let sessionId = ObjectIdentifier(session)
            
            self.lock.lock()
            let lastDate = self.lastActivity[sessionId] ?? .distantPast
            self.lock.unlock()
            
            let timeSinceLastActivity = now.timeIntervalSince(lastDate)
            let isStale = timeSinceLastActivity > timeout
            
            let isPrimary = (sessionId == primary)
            if isPrimary && !isStale {
                let isWeak = timeSinceLastActivity > 12
                DispatchQueue.main.async {
                    if AppState.shared.isConnectionWeak != isWeak {
                        AppState.shared.isConnectionWeak = isWeak
                        if isWeak {
                            print("[websocket] Primary session connection is weak. Time since last activity: \(Int(timeSinceLastActivity))s")
                        } else {
                            print("[websocket] Primary session connection recovered.")
                        }
                    }
                }
            }
            
            if isStale {
                let isPrimary = (sessionId == primary)
                if isPrimary {
                    self.lock.lock()
                    let alreadyRestarting = self.isRestarting
                    self.lock.unlock()
                    
                    if alreadyRestarting {
                        return
                    }
                    
                    print("[websocket] Primary session \(sessionId) is stale (>\(Int(timeout))s). Disconnecting now.")
                    
                    self.lock.lock()
                    self.isRestarting = true
                    self.lock.unlock()
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.0) { [weak self] in
                        guard let self = self else { return }
                        
                        self.lock.lock()
                        let currentPrimary = self.primarySessionID
                        self.lock.unlock()
                        
                        guard currentPrimary == sessionId, AppState.shared.device != nil else {
                            self.lock.lock()
                            self.isRestarting = false
                            self.lock.unlock()
                            print("[websocket] Grace period expired but primary session changed or device disconnected. Cancelling restart.")
                            return
                        }
                        
                        AppState.shared.disconnectDevice(manual: false)
                        ADBConnector.disconnectADB()
                        AppState.shared.adbConnected = false

                        self.lock.lock()
                        self.isRestarting = false
                        self.lock.unlock()
                        
                        self.restartServer()
                    }
                    return // Let the restart handle everything; stop iterating
                } else {
                    // Non-primary zombie — just evict it without touching app state
                    print("[websocket] Non-primary session \(sessionId) is stale. Force-closing silently.")
                    self.lock.lock()
                    self.activeSessions.removeAll { $0 === session }
                    self.lastActivity.removeValue(forKey: sessionId)
                    session.writeBinary([]) // Force-close
                    self.lock.unlock()
                    continue
                }
            }
            
            let pingJson = "{\"type\":\"ping\",\"data\":{}}"
            
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self = self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                // The session may have been closed (restartServer, eviction) after the ping was queued.
                guard self.activeSessions.contains(where: { $0 === session }) else { return }
                let ping = MessageEnvelope.stamp(Data(pingJson.utf8))
                if let key = key, let encrypted = encryptData(ping, using: key) {
                    session.writeText(encrypted)
                } else {
                    session.writeText(String(decoding: ping, as: UTF8.self))
                }
            }
        }
    }
}
