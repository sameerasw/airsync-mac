//
//  BLEClockSampler.swift
//  airsync-mac
//

import Foundation

final class BLEClockSampler {
    static let shared = BLEClockSampler()

    private let burstCount = 8
    private let burstSpacing = 0.25
    private let period: TimeInterval = 15
    private var timer: Timer?

    func start() {
        guard TimingLog.shared.enabled else { return }
        burst()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: period, repeats: true) { _ in
            MainActor.assumeIsolated { BLECentralManager.shared.sendClockProbe() }
        }
    }

    func sessionStarted() {
        guard TimingLog.shared.enabled else { return }
        burst()
    }

    func finish(_ done: @escaping () -> Void) {
        timer?.invalidate()
        timer = nil
        guard TimingLog.shared.enabled, BLECentralManager.shared.isSealed else {
            done()
            return
        }
        burst()
        DispatchQueue.main.asyncAfter(deadline: .now() + burstSpacing * Double(burstCount) + 1) { done() }
    }

    private func burst() {
        for index in 0..<burstCount {
            DispatchQueue.main.asyncAfter(deadline: .now() + burstSpacing * Double(index)) {
                BLECentralManager.shared.sendClockProbe()
            }
        }
    }
}
