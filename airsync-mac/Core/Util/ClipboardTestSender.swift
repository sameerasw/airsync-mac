//
//  ClipboardTestSender.swift
//  airsync-mac
//

import AppKit
import Combine
import Foundation

final class ClipboardTestSender: ObservableObject {
    static let shared = ClipboardTestSender()

    @Published private(set) var running = false
    @Published private(set) var sent = 0
    @Published private(set) var total = 0

    private var task: Task<Void, Never>?

    func start(_ plan: ClipboardTestPlan) -> Bool {
        guard plan.valid, !running, TimingLog.shared.enabled else { return false }
        let saved = NSPasteboard.general.string(forType: .string)
        TimingLog.shared.stop()
        TimingLog.shared.start(label: plan.label)
        BLEClockSampler.shared.start()
        var generator = SystemRandomNumberGenerator()
        let delays = plan.delays(using: &generator)
        running = true
        sent = 0
        total = plan.count
        task = Task { @MainActor [weak self] in
            for (index, delay) in delays.enumerated() {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                if Task.isCancelled { break }
                let seq = index + 1
                let text = ClipboardTestPlan.text(seq: seq, sizeBytes: plan.sizeBytes)
                TimingLog.shared.generated(type: "clipboard", seq: seq, size: text.utf8.count)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self?.sent = seq
            }
            if !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(plan.intervalMs) * 1_000_000)
            }
            if let saved, !saved.isEmpty {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(saved, forType: .string)
            }
            self?.running = false
        }
        return true
    }

    func stop() {
        task?.cancel()
    }
}
