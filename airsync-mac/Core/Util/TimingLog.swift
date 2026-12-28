//
//  TimingLog.swift
//  airsync-mac
//

import AppKit
import Foundation

nonisolated final class TimingLog: @unchecked Sendable {
    static let shared = TimingLog()

    private let recorder = TimingRecorder(device: "mac")
    private let queue = DispatchQueue(label: "com.airsync.timinglog", qos: .utility)
    private let lock = NSLock()
    private var flushTimer: DispatchSourceTimer?
    private var fileURL: URL?
    private var notificationKeys: [String: (envelopeId: String?, bleKey: String?)] = [:]
    private var pendingClipboard: (wall: Int64, mono: Int64, seq: Int?)?
    private var pendingBleEnvelope: String?
    private var pendingTestSeq: Int?
    private var writes: [String: Int] = [:]

    var enabled: Bool { recorder.enabled }

    var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AirSync/Timing", isDirectory: true)
    }

    func start(label: String? = nil) {
        guard !recorder.enabled else { return }
        let started = Date()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime, .withTimeZone]
        let stamp = formatter.string(from: started).replacingOccurrences(of: ":", with: "").replacingOccurrences(of: "-", with: "")
        let version = TimingRecorder.sanitizeLabel(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("airsync-timing-mac-\(stamp)-v\(version).csv")
        let head = "# airsync timing log\n# device=mac\n# app_version=\(version)\n# started=\(ISO8601DateFormatter().string(from: started))\n\(TimingRecorder.header)\n"
        queue.async { try? Data(head.utf8).write(to: url) }
        lock.lock()
        fileURL = url
        lock.unlock()
        recorder.start(label: label.map { "\($0)-\(stamp)" } ?? "run-\(stamp)")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.flush() }
        timer.resume()
        flushTimer = timer
    }

    func stop() {
        guard recorder.enabled else { return }
        recorder.stop()
        flushTimer?.cancel()
        flushTimer = nil
        queue.async { [weak self] in self?.flush() }
        lock.lock()
        notificationKeys.removeAll()
        writes.removeAll()
        pendingClipboard = nil
        pendingBleEnvelope = nil
        pendingTestSeq = nil
        lock.unlock()
    }

    func clear() {
        stop()
        let dir = directory
        queue.async { try? FileManager.default.removeItem(at: dir) }
    }

    func reveal() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([directory])
    }

    func event(_ event: String, type: String, direction: String, transport: String,
                           envelopeId: String? = nil, bleKey: String? = nil, size: Int = 0) {
        guard recorder.enabled else { return }
        recorder.record(event: event, type: type, direction: direction, transport: transport, envelopeId: envelopeId, bleKey: bleKey, size: size)
    }

    func clock(offsetMs: Double, rttMs: Double, transport: String = "wifi") {
        guard recorder.enabled else { return }
        recorder.record(event: "clock", type: "ping", direction: "mac_to_phone", transport: transport, offsetMs: offsetMs, rttMs: rttMs)
    }

    func generated(type: String, seq: Int, size: Int) {
        guard recorder.enabled else { return }
        lock.lock()
        pendingTestSeq = seq
        lock.unlock()
        recorder.record(event: "gen", type: type, direction: "mac_to_phone", transport: "", size: size, seq: seq)
    }

    func bindNotification(_ notificationId: String, envelopeId: String? = nil, bleKey: String? = nil) {
        guard recorder.enabled else { return }
        lock.lock()
        if notificationKeys.count > 512 { notificationKeys.removeAll() }
        notificationKeys[notificationId] = (envelopeId, bleKey)
        lock.unlock()
    }

    func notificationAdded(_ notificationId: String) {
        guard recorder.enabled else { return }
        lock.lock()
        let key = notificationKeys.removeValue(forKey: notificationId)
        lock.unlock()
        guard let key else { return }
        recorder.record(event: "t3", type: "notification", direction: "phone_to_mac",
                        transport: key.bleKey == nil ? "wifi" : "ble", envelopeId: key.envelopeId, bleKey: key.bleKey)
    }

    func clipboardCaptured() {
        guard recorder.enabled else { return }
        lock.lock()
        pendingClipboard = (Int64(Date().timeIntervalSince1970 * 1000), Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000), pendingTestSeq)
        pendingTestSeq = nil
        lock.unlock()
    }

    func bindClipboard(envelopeId: String, size: Int) {
        guard recorder.enabled else { return }
        lock.lock()
        let start = pendingClipboard
        pendingClipboard = nil
        pendingBleEnvelope = envelopeId
        lock.unlock()
        guard let start else { return }
        recorder.record(event: "t0", type: "clipboard", direction: "mac_to_phone", transport: "",
                        envelopeId: envelopeId, size: size, seq: start.seq, wallMs: start.wall, monoMs: start.mono)
    }

    func sent(type: String, transport: String, envelopeId: String?, size: Int, bleKey: String? = nil) {
        guard recorder.enabled else { return }
        lock.lock()
        var resend = 0
        var envelope = envelopeId
        if envelope == nil, transport == "ble" {
            envelope = pendingBleEnvelope
            pendingBleEnvelope = nil
        }
        if let envelope {
            resend = (writes[envelope] ?? -1) + 1
            writes[envelope] = resend
        }
        lock.unlock()
        recorder.record(event: "t1", type: type, direction: "mac_to_phone", transport: transport,
                        envelopeId: envelope, bleKey: bleKey, size: size, resend: resend)
    }

    private func flush() {
        let rows = recorder.drain()
        lock.lock()
        let target = fileURL
        lock.unlock()
        guard !rows.isEmpty, let url = target, let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((rows.joined(separator: "\n") + "\n").utf8))
    }
}
