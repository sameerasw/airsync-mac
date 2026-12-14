//
//  MirrorHaptics.swift
//  AirSync
//

import AppKit

final class MirrorHaptics {
    static let shared = MirrorHaptics()

    private typealias DeviceList = @convention(c) () -> Unmanaged<CFArray>?
    private typealias DeviceID = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias Create = @convention(c) (UInt64) -> Unmanaged<CFTypeRef>?
    private typealias Open = @convention(c) (CFTypeRef) -> Int32
    private typealias Actuate = @convention(c) (CFTypeRef, Int32, UInt32, Float, Float) -> Int32

    private let lightPulse: Int32 = 3
    private let mediumPulse: Int32 = 4
    private let strongPulse: Int32 = 6

    private var actuators: [CFTypeRef] = []
    private var actuate: Actuate?
    private var lastRumble: TimeInterval = 0

    private init() {
        openActuators()
    }

    func rumble(intensity: CGFloat, time: TimeInterval) {
        let level = min(1, max(0, intensity))
        guard time - lastRumble >= 0.09 - 0.055 * TimeInterval(level) else { return }
        lastRumble = time
        perform(level < 0.6 ? lightPulse : mediumPulse, fallback: .alignment)
    }

    func tick() {
        perform(strongPulse, fallback: .levelChange)
    }

    private func perform(_ pulse: Int32, fallback: NSHapticFeedbackManager.FeedbackPattern) {
        if fire(pulse) { return }
        openActuators()
        if fire(pulse) { return }
        NSHapticFeedbackManager.defaultPerformer.perform(fallback, performanceTime: .now)
    }

    private func fire(_ pulse: Int32) -> Bool {
        guard let actuate else { return false }
        return actuators.reduce(false) { fired, actuator in
            actuate(actuator, pulse, 0, 0, 0) == 0 || fired
        }
    }

    private func openActuators() {
        actuators = []
        guard let framework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW),
              let listSymbol = dlsym(framework, "MTDeviceCreateList"),
              let idSymbol = dlsym(framework, "MTDeviceGetDeviceID"),
              let createSymbol = dlsym(framework, "MTActuatorCreateFromDeviceID"),
              let openSymbol = dlsym(framework, "MTActuatorOpen"),
              let actuateSymbol = dlsym(framework, "MTActuatorActuate") else { return }

        let deviceList = unsafeBitCast(listSymbol, to: DeviceList.self)
        let deviceID = unsafeBitCast(idSymbol, to: DeviceID.self)
        let create = unsafeBitCast(createSymbol, to: Create.self)
        let open = unsafeBitCast(openSymbol, to: Open.self)
        actuate = unsafeBitCast(actuateSymbol, to: Actuate.self)

        guard let devices = deviceList()?.takeRetainedValue() else { return }
        for index in 0..<CFArrayGetCount(devices) {
            guard let device = CFArrayGetValueAtIndex(devices, index) else { continue }
            var id: UInt64 = 0
            guard deviceID(device, &id) == 0, let actuator = create(id)?.takeRetainedValue(), open(actuator) == 0 else { continue }
            actuators.append(actuator)
        }
    }
}
