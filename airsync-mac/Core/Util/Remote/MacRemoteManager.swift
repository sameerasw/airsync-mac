//
//  MacRemoteManager.swift
//  airsync-mac
//
//  Created by AirSync on 2026-01-10.
//

import Foundation
import Cocoa
import Carbon
import AudioToolbox
import CoreGraphics
import Combine

class MacRemoteManager: ObservableObject {
    static let shared = MacRemoteManager()
    
    @Published var lastVolumeLevel: Int = 0
    private var volumeCheckTimer: Timer?
    private var isMonitoring = false
    
    // Key codes
    enum Key: Int {
        case leftArrow = 123
        case rightArrow = 124
        case downArrow = 125
        case upArrow = 126
        case space = 49
        case enter = 36
        case escape = 53
    }
    
    // Media keys (System defined)
    enum MediaKey: Int32 {
        case playPause = 16 // NX_KEYTYPE_PLAY
        case next = 19     // NX_KEYTYPE_NEXT
        case previous = 20 // NX_KEYTYPE_PREVIOUS
        case fast = 17     // NX_KEYTYPE_FAST
        case rewind = 18   // NX_KEYTYPE_REWIND
        case soundUp = 0   // NX_KEYTYPE_SOUND_UP
        case soundDown = 1 // NX_KEYTYPE_SOUND_DOWN
        case mute = 7      // NX_KEYTYPE_MUTE
        case brightnessUp = 2   // NX_KEYTYPE_BRIGHTNESS_UP
        case brightnessDown = 3 // NX_KEYTYPE_BRIGHTNESS_DOWN
    }
    
    private init() {
        // Initialize last known volume
        self.lastVolumeLevel = getVolume()
    }
    
    deinit {
        volumeCheckTimer?.invalidate()
    }
    
    // MARK: - Permissions
    
    func isAccessibilityTrusted() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }
    
    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    func lockScreen() {
        let libPath = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        if let handle = dlopen(libPath, RTLD_NOW) {
            if let sym = dlsym(handle, "SACLockScreenImmediate") {
                let lockFunc = unsafeBitCast(sym, to: (@convention(c) () -> Void).self)
                lockFunc()
            }
            dlclose(handle)
        } else {
            // Fallback to keyboard shortcut if dlopen fails (unlikely)
            executeAppleScript("tell application \"System Events\" to keystroke \"q\" using {control down, command down}")
        }
    }

    func startScreensaver() {
        // Start the screensaver engine
        executeAppleScript("do shell script \"open -a ScreenSaverEngine\"")
    }
    
    // MARK: - Input Simulation
    
    func simulateMouseRelativeMove(dx: CGFloat, dy: CGFloat) {
        // CGEvent's location is already in global CoreGraphics coordinates (top-left of the primary display),
        // so it stays correct with multiple displays, unlike flipping NSEvent.mouseLocation with one screen's height.
        guard let currentPos = CGEvent(source: nil)?.location else { return }
        let newPos = CGPoint(x: currentPos.x + dx, y: currentPos.y + dy)
        
        if let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: newPos, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }
    
    func simulateMouseClick(button: CGMouseButton, isDown: Bool) {
        guard let currentPos = CGEvent(source: nil)?.location else { return }

        let mouseType: CGEventType
        switch button {
        case .left: mouseType = isDown ? .leftMouseDown : .leftMouseUp
        case .right: mouseType = isDown ? .rightMouseDown : .rightMouseUp
        case .center: mouseType = isDown ? .otherMouseDown : .otherMouseUp
        @unknown default: return
        }
        
        if let event = CGEvent(mouseEventSource: nil, mouseType: mouseType, mouseCursorPosition: currentPos, mouseButton: button) {
            event.post(tap: .cghidEventTap)
        }
    }

    func simulateMouseScroll(dx: CGFloat, dy: Double) {
        // wheel1 is vertical, wheel2 is horizontal
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)
        event?.post(tap: .cghidEventTap)
    }

    func simulateKeyCode(_ code: Int, modifiers: [String] = []) {
        let flags = parseModifiers(modifiers)
        let src: CGEventSource? = nil // Better compatibility for system shortcuts
        
        let keyDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: false)
        
        keyDown?.flags = flags
        keyUp?.flags = flags
        
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
    
    func simulateText(_ text: String, modifiers: [String] = []) {
        let flags = parseModifiers(modifiers)
        let src: CGEventSource? = nil
        
        for char in text {
            // Create a blank event
            if let event = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                var charCode = Array(String(char).utf16)
                event.keyboardSetUnicodeString(stringLength: charCode.count, unicodeString: &charCode)
                event.flags = flags
                event.post(tap: .cghidEventTap)
            }
            
             if let eventUp = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                 eventUp.flags = flags
                 eventUp.post(tap: .cghidEventTap)
             }
        }
    }
    
    private func parseModifiers(_ modifiers: [String]) -> CGEventFlags {
        var flags: CGEventFlags = []
        for mod in modifiers {
            switch mod.lowercased() {
            case "shift": flags.insert(.maskShift)
            case "ctrl", "control": flags.insert(.maskControl)
            case "option", "alt": flags.insert(.maskAlternate)
            case "command", "cmd": flags.insert(.maskCommand)
            case "fn": flags.insert(.maskSecondaryFn)
            default: break
            }
        }
        if !modifiers.isEmpty {
            print("[MacRemoteManager] Active modifiers: \(modifiers) -> flags: \(flags.rawValue)")
        }
        return flags
    }
    
    // Traditional toggle removed in favor of real-time setModifierState

    func simulateKey(_ key: Key) {
        simulateKeyCode(key.rawValue)
    }
    
    func simulateMediaKey(_ key: MediaKey) {
        func doKey(down: Bool) {
            let performVal = Int((key.rawValue << 16) | (down ? 0xa00 : 0xb00))
            
            if let event = NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: .init(rawValue: 0xa00),
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: performVal,
                data2: -1
            ) {
                event.cgEvent?.post(tap: .cghidEventTap)
            }
        }
        
        doKey(down: true)
        doKey(down: false)
    }
    
    // MARK: - Volume Control
    
    func setVolume(_ percent: Int) {
        let constrained = max(0, min(100, percent))
        setSystemVolume(Float(constrained) / 100.0)
        
        // Update local state immediately for responsiveness
        self.lastVolumeLevel = constrained
        notifyVolumeChange()
    }
    
    func getVolume() -> Int {
        let vol = getSystemVolume()
        return Int(vol * 100)
    }
    
    func increaseVolume() {
        // Using media keys gives visual feedback (OSD)
        simulateMediaKey(.soundUp)
        // Update tracking
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.lastVolumeLevel = self.getVolume()
            self.notifyVolumeChange()
        }
    }
    
    func decreaseVolume() {
        simulateMediaKey(.soundDown)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.lastVolumeLevel = self.getVolume()
            self.notifyVolumeChange()
        }
    }
    
    func toggleMute() {
        simulateMediaKey(.mute)
    }

    func increaseBrightness() {
        let current = getSystemBrightness()
        let newLevel = min(1.0, current + 0.0625)
        setSystemBrightness(newLevel)
        print("[MacRemoteManager] Increasing brightness to \(newLevel)")
    }

    func decreaseBrightness() {
        let current = getSystemBrightness()
        let newLevel = max(0.0, current - 0.0625)
        setSystemBrightness(newLevel)
        print("[MacRemoteManager] Decreasing brightness to \(newLevel)")
    }
    
    // MARK: - CoreAudio Implementation
    
    private func getSystemBrightness() -> Float {
        let libPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(libPath, RTLD_NOW) else { return 0.5 }
        defer { dlclose(handle) }
        
        typealias GetBrightnessPtr = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        if let sym = dlsym(handle, "DisplayServicesGetBrightness") {
            let getBrightness = unsafeBitCast(sym, to: GetBrightnessPtr.self)
            var brightness: Float = 0
            let result = getBrightness(CGMainDisplayID(), &brightness)
            if result == 0 {
                return brightness
            }
        }
        return 0.5
    }

    private func setSystemBrightness(_ level: Float) {
        let libPath = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(libPath, RTLD_NOW) else { return }
        defer { dlclose(handle) }
        
        typealias SetBrightnessPtr = @convention(c) (CGDirectDisplayID, Float) -> Int32
        if let sym = dlsym(handle, "DisplayServicesSetBrightness") {
            let setBrightness = unsafeBitCast(sym, to: SetBrightnessPtr.self)
            let newLevel = max(0.0, min(1.0, level))
            _ = setBrightness(CGMainDisplayID(), newLevel)
        }
    }
    
    private func getSystemVolume() -> Float {
        var defaultOutputDeviceID = AudioDeviceID(0)
        var defaultOutputDeviceIDSize = UInt32(MemoryLayout.size(ofValue: defaultOutputDeviceID))
        
        var getDefaultOutputDevicePropertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status1 = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &getDefaultOutputDevicePropertyAddress,
            0,
            nil,
            &defaultOutputDeviceIDSize,
            &defaultOutputDeviceID
        )
        
        guard status1 == noErr else { return 0.0 }
        
        var volume = Float32(0.0)
        var volumeSize = UInt32(MemoryLayout.size(ofValue: volume))
        
        var volumePropertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status2 = AudioObjectGetPropertyData(
            defaultOutputDeviceID,
            &volumePropertyAddress,
            0,
            nil,
            &volumeSize,
            &volume
        )
        
        if status2 == noErr {
            return volume
        } else {
            return 0.0
        }
    }
    
    private func setSystemVolume(_ volume: Float) {
        var defaultOutputDeviceID = AudioDeviceID(0)
        var defaultOutputDeviceIDSize = UInt32(MemoryLayout.size(ofValue: defaultOutputDeviceID))
        
        var getDefaultOutputDevicePropertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        
        let status1 = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &getDefaultOutputDevicePropertyAddress,
            0,
            nil,
            &defaultOutputDeviceIDSize,
            &defaultOutputDeviceID
        )
        
        guard status1 == noErr else { return }
        
        var volumeToSet = Float32(volume)
        let volumeSize = UInt32(MemoryLayout.size(ofValue: volumeToSet))
        
        var volumePropertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        
        AudioObjectSetPropertyData(
            defaultOutputDeviceID,
            &volumePropertyAddress,
            0,
            nil,
            volumeSize,
            &volumeToSet
        )
    }
    
    // MARK: - Monitoring & Sync
    
    // Callers are often socket threads with no running run loop, so the timer is managed on main
    func startVolumeMonitoring() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.startVolumeMonitoring() }
            return
        }
        guard !isMonitoring else { return }
        isMonitoring = true
        print("[MacRemoteManager] Starting volume monitoring")
        
        checkVolumeChange()
        
        // Start timer
        volumeCheckTimer = Timer.scheduledTimer(withTimeInterval: 7.0, repeats: true) { [weak self] _ in
            self?.checkVolumeChange()
        }
    }
    
    func stopVolumeMonitoring() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.stopVolumeMonitoring() }
            return
        }
        guard isMonitoring else { return }
        isMonitoring = false
        print("[MacRemoteManager] Stopping volume monitoring")
        
        volumeCheckTimer?.invalidate()
        volumeCheckTimer = nil
    }
    
    private func checkVolumeChange() {
        let current = getVolume()
        if current != lastVolumeLevel {
            lastVolumeLevel = current
            notifyVolumeChange()
        }
    }
    
    private func notifyVolumeChange() {
        DispatchQueue.main.async {
            // Send update via WebSocket
            let levelInt = self.lastVolumeLevel
            print("[MacRemoteManager] Notifying volume change: \(levelInt)%")
            WebSocketServer.shared.sendMacVolumeUpdate(level: levelInt)
        }
    }
    
    // MARK: - Helpers
    
    @discardableResult
    private func executeAppleScript(_ source: String) -> String? {
        var error: NSDictionary?
        if let script = NSAppleScript(source: source) {
            let output = script.executeAndReturnError(&error)
            if let err = error {
                print("AppleScript error: \(err)")
                return nil
            }
            return output.stringValue
        }
        return nil
    }
}
