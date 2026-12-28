//
//  TimingRecorder.swift
//  airsync-mac
//

import Foundation

nonisolated final class TimingRecorder {
    static let header = "run,device,event,envelope_id,ble_key,type,direction,transport,size,resend,wall_ms,mono_ms,offset_ms,rtt_ms"
    static let events: Set<String> = ["t0", "post", "t1", "t2", "t3", "t3_written", "ack", "clock"]
    static let types: Set<String> = ["notification", "clipboard", "ping"]
    static let directions: Set<String> = ["phone_to_mac", "mac_to_phone"]
    static let transports: Set<String> = ["wifi", "ble"]

    private let device: String
    private let maxRows: Int
    private let wallClock: () -> Int64
    private let monoClock: () -> Int64
    private let lock = NSLock()
    private var pending: [String] = []
    private var written = 0
    private(set) var dropped = 0
    private(set) var runLabel = ""
    private var isEnabled = false

    var enabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isEnabled
    }

    init(device: String, maxRows: Int = 200_000,
         wallClock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
         monoClock: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }) {
        self.device = device
        self.maxRows = maxRows
        self.wallClock = wallClock
        self.monoClock = monoClock
    }

    func start(label: String) {
        lock.lock()
        runLabel = Self.sanitizeLabel(label)
        pending.removeAll()
        written = 0
        dropped = 0
        isEnabled = true
        lock.unlock()
    }

    func stop() {
        lock.lock()
        isEnabled = false
        lock.unlock()
    }

    func record(event: String, type: String, direction: String, transport: String,
                envelopeId: String? = nil, bleKey: String? = nil, size: Int = 0, resend: Int = 0,
                offsetMs: Double? = nil, rttMs: Double? = nil, wallMs: Int64? = nil, monoMs: Int64? = nil) {
        guard enabled else { return }
        let fields = [
            runLabel,
            device,
            Self.pick(event, Self.events),
            Self.identifier(envelopeId, Self.isEnvelopeId),
            Self.identifier(bleKey, Self.isBleKey),
            Self.pick(type, Self.types),
            Self.pick(direction, Self.directions),
            Self.pick(transport, Self.transports),
            String(max(size, 0)),
            String(max(resend, 0)),
            String(wallMs ?? wallClock()),
            String(monoMs ?? monoClock()),
            offsetMs.map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "",
            rttMs.map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? ""
        ]
        let row = fields.map(Self.escape).joined(separator: ",")
        lock.lock()
        defer { lock.unlock() }
        guard isEnabled else { return }
        guard written + pending.count < maxRows else {
            dropped += 1
            return
        }
        pending.append(row)
    }

    func drain() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let rows = pending
        written += rows.count
        pending.removeAll()
        return rows
    }

    static func escape(_ value: String) -> String {
        guard value.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func sanitizeLabel(_ label: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let cleaned = String(label.map { allowed.contains($0) ? $0 : "_" }.prefix(40))
        return cleaned.isEmpty ? "run" : cleaned
    }

    private static func pick(_ value: String, _ allowed: Set<String>) -> String {
        if value.isEmpty { return "" }
        return allowed.contains(value) ? value : "other"
    }

    private static func identifier(_ value: String?, _ isValid: (String) -> Bool) -> String {
        guard let value, isValid(value) else { return "" }
        return value
    }

    static func isEnvelopeId(_ value: String) -> Bool {
        (1...64).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func isBleKey(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...16).contains(parts[0].count), (1...20).contains(parts[1].count) else { return false }
        return parts[0].allSatisfy { $0.isHexDigit && !$0.isUppercase } && parts[1].allSatisfy { $0.isASCII && $0.isNumber }
    }
}

nonisolated enum ClockOffset {
    struct Sample: Equatable {
        let offsetMs: Double
        let rttMs: Double
    }

    static func compute(t1: Int64, t2: Int64, t3: Int64, t4: Int64) -> Sample? {
        guard t4 >= t1, t3 >= t2 else { return nil }
        let rtt = Double((t4 - t1) - (t3 - t2))
        guard rtt >= 0 else { return nil }
        return Sample(offsetMs: Double((t2 - t1) + (t3 - t4)) / 2, rttMs: rtt)
    }
}
