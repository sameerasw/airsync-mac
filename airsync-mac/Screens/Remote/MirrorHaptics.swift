//
//  MirrorHaptics.swift
//  AirSync
//

import AppKit

final class MirrorHaptics {
    static let shared = MirrorHaptics()

    private var lastRumble: TimeInterval = 0

    func rumble(intensity: CGFloat, time: TimeInterval) {
        let level = min(1, max(0, intensity))
        guard time - lastRumble >= 0.09 - 0.055 * TimeInterval(level) else { return }
        lastRumble = time
        perform(level < 0.6 ? .alignment : .levelChange)
    }

    func tick() {
        perform(.levelChange)
    }

    private func perform(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }
}
