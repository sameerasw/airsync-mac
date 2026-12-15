//
//  WebSocketServer+Recovery.swift
//  airsync-mac
//

import Foundation
import AppKit

extension WebSocketServer {
    private var isServerStarted: Bool {
        if case .started = AppState.shared.webSocketStatus { return true }
        return false
    }

    /// Retries start() with a growing delay (2, 4, 8, 16, then every 30 s) until a listener is up.
    func scheduleStartRetry(port: UInt16) {
        lock.lock()
        guard shouldRun else {
            lock.unlock()
            return
        }
        startRetryWorkItem?.cancel()
        startRetryCount += 1
        let delay = min(pow(2.0, Double(startRetryCount)), 30)
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stillWanted = self.shouldRun
            self.lock.unlock()
            if stillWanted { self.start(port: port) }
        }
        startRetryWorkItem = item
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func noteStartSucceeded() {
        lock.lock()
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        startRetryCount = 0
        lock.unlock()
    }

    func observeWakeIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    // The network needs a moment after wake. Sockets from before the sleep can't be trusted, so a
    // server with no live session (or one that never came up) is restarted from scratch.
    private func handleWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let running = self.shouldRun
            let hasSessions = !self.activeSessions.isEmpty
            self.lock.unlock()
            guard running else { return }
            if !hasSessions || !self.isServerStarted {
                print("[websocket] Mac woke up, restarting the server")
                self.restartServer()
            }
        }
    }

    /// Called when the network path becomes usable. If it was down in between and the listener has
    /// no live session, restart it even when the IP is unchanged.
    func handleNetworkAvailable() {
        lock.lock()
        let wasDown = networkWasDown
        networkWasDown = false
        let hasSessions = !activeSessions.isEmpty
        lock.unlock()

        let restartScheduled = checkNetworkChange()
        guard wasDown, !restartScheduled else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if !hasSessions || !self.isServerStarted {
                print("[websocket] (network) Network is back, restarting the server")
                self.restartServer()
            }
        }
    }
}
