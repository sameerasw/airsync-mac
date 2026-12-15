//
//  ScreenLockMonitor.swift
//  AirSync
//

import Foundation
import CoreGraphics

final class ScreenLockMonitor: NSObject {
    static let shared = ScreenLockMonitor()

    enum Event: String, CaseIterable {
        case locked = "com.apple.screenIsLocked"
        case unlocked = "com.apple.screenIsUnlocked"
        case screensaverStarted = "com.apple.screensaver.didstart"
        case screensaverStopped = "com.apple.screensaver.didstop"
    }

    private(set) var isLocked = false
    var onChange: () -> Void = { WebSocketServer.shared.sendLockStatus() }
    var readLockDelay: () async -> TimeInterval? = { await ScreenLockMonitor.systemLockDelay() }

    private var isStarted = false
    private var isSessionLocked = false
    private var lockedAt: Date?
    private var screensaverStartedAt: Date?
    private var lockDelay: TimeInterval?
    private var pendingUpdate: DispatchWorkItem?
    private var graceUpdate: DispatchWorkItem?

    func start() {
        guard !isStarted else { return }
        isStarted = true
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        isSessionLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
        isLocked = isSessionLocked
        for event in Event.allCases {
            DistributedNotificationCenter.default().addObserver(
                self,
                selector: #selector(received(_:)),
                name: Foundation.Notification.Name(event.rawValue),
                object: nil,
                suspensionBehavior: .deliverImmediately
            )
        }
    }

    @objc private func received(_ notification: Foundation.Notification) {
        guard let event = Event(rawValue: notification.name.rawValue) else { return }
        handle(event)
    }

    func handle(_ event: Event) {
        switch event {
        case .locked:
            isSessionLocked = true
            lockedAt = Date()
        case .unlocked:
            isSessionLocked = false
            lockedAt = nil
            endScreensaver()
        case .screensaverStarted:
            let wasAlreadyLocked = isSessionLocked && Date().timeIntervalSince(lockedAt ?? .distantPast) > 2
            guard !wasAlreadyLocked else { break }
            let startedAt = Date()
            screensaverStartedAt = startedAt
            lockDelay = nil
            Task {
                let delay = await readLockDelay()
                guard screensaverStartedAt == startedAt else { return }
                lockDelay = delay
                if let delay {
                    graceUpdate = schedule(after: max(0, delay - Date().timeIntervalSince(startedAt)) + 0.5)
                }
                pendingUpdate = schedule(after: 0.5)
            }
        case .screensaverStopped:
            endScreensaver()
        }
        pendingUpdate?.cancel()
        pendingUpdate = schedule(after: 0.5)
    }

    static func parseLockDelay(_ output: String) -> TimeInterval? {
        if output.contains("delay is immediate") { return 0 }
        if let match = output.firstMatch(of: #/delay is (\d+) seconds/#) {
            return TimeInterval(match.1)
        }
        return nil
    }

    static func systemLockDelay() async -> TimeInterval? {
        let output = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/sysadminctl")
            process.arguments = ["-screenLock", "status"]
            process.environment = [:]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            guard (try? process.run()) != nil else { return "" }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
        return parseLockDelay(output)
    }

    private func endScreensaver() {
        screensaverStartedAt = nil
        graceUpdate?.cancel()
    }

    private func schedule(after delay: TimeInterval) -> DispatchWorkItem {
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.update() }
        }
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay, execute: work)
        return work
    }

    private func update() {
        var locked = isSessionLocked
        if locked, let startedAt = screensaverStartedAt {
            locked = lockDelay.map { Date().timeIntervalSince(startedAt) >= $0 } ?? false
        }
        guard locked != isLocked else { return }
        isLocked = locked
        onChange()
    }
}
