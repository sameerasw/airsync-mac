//
//  CastInput.swift
//  airsync-mac
//
//  Turns touch / key events from the phone into real mouse and keyboard events on the Mac.
//  Positions are fractions (0...1) of the cast display, so the phone never needs to know the Mac's resolution.
//  Every point is clamped INSIDE the cast display. Needs the Accessibility permission (same as the existing remote keyboard).
//

import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

final class CastInput {
    private(set) var displayID: CGDirectDisplayID = CGMainDisplayID()
    private var noKeys = false
    private var downButtons: [String] = []          // buttons currently held ("l", "r", "m")
    private var heldKeys = Set<String>()
    private var flags: CGEventFlags = []
    private var lastClick = (button: "", time: 0.0, x: 0.0, y: 0.0, count: 0)
    private let source = CGEventSource(stateID: .hidSystemState)

    static func accessibilityGranted(prompt: Bool = false) -> Bool {
        let opts = ["AXTrustedCheckOptionPrompt" as CFString: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    /// noKeys: an extended display takes pointer / touch only, never keys or typed text.
    func begin(displayID: CGDirectDisplayID, noKeys: Bool = false) {
        releaseAll()
        self.displayID = displayID
        self.noKeys = noKeys
    }

    func end() { releaseAll() }

    /// Lets go of every button and key we pressed. Called on revoke, stop, disconnect.
    func releaseAll() {
        let p = currentPoint()
        for b in downButtons { postButton(b, down: false, at: p, count: 1) }
        downButtons.removeAll()
        for c in heldKeys { if let vk = CastInput.keyCodes[c] { postKey(vk, down: false) } }
        heldKeys.removeAll()
        flags = []
    }

    private func currentPoint() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func point(_ fx: Double, _ fy: Double) -> CGPoint {
        let b = CGDisplayBounds(displayID)
        func f(_ n: Double) -> Double { n.isFinite ? min(1, max(0, n)) : 0 }
        return CGPoint(x: b.minX + f(fx) * (b.width - 1), y: b.minY + f(fy) * (b.height - 1))
    }

    /// One event from the phone. `e` is the `data` object of a `castInput` message.
    func handle(_ e: [String: Any]) {
        guard let kind = e["k"] as? String else { return }
        switch kind {
        case "m":   // mouse: a = move|down|up|wheel, b = l|r|m, x,y fractions, dx,dy wheel
            let a = e["a"] as? String ?? ""
            let p = point((e["x"] as? Double) ?? 0, (e["y"] as? Double) ?? 0)
            let b = e["b"] as? String ?? "l"
            switch a {
            case "move":
                postMove(p)
            case "down":
                postMove(p)
                let now = ProcessInfo.processInfo.systemUptime
                let near = lastClick.button == b && now - lastClick.time <= 0.5 && abs(lastClick.x - p.x) <= 4 && abs(lastClick.y - p.y) <= 4
                lastClick = (b, now, p.x, p.y, near ? min(3, lastClick.count + 1) : 1)
                if !downButtons.contains(b) { downButtons.append(b) }
                postButton(b, down: true, at: p, count: lastClick.count)
            case "up":
                guard let i = downButtons.firstIndex(of: b) else { return }
                downButtons.remove(at: i)
                postButton(b, down: false, at: p, count: max(1, lastClick.count))
            case "wheel":
                let dx = Int32(max(-2000, min(2000, (e["dx"] as? Double) ?? 0)))
                let dy = Int32(max(-2000, min(2000, (e["dy"] as? Double) ?? 0)))
                postMove(p)
                CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)?.post(tap: .cghidEventTap)
            default: break
            }
        case "k":   // key: a = down|up, c = DOM code
            guard !noKeys, let a = e["a"] as? String, let c = e["c"] as? String, let vk = CastInput.keyCodes[c] else { return }
            let down = a == "down"
            if down { heldKeys.insert(c) } else if heldKeys.remove(c) == nil { return }
            if let m = CastInput.modifierFlag[c] { if down { flags.insert(m) } else { flags.remove(m) } }
            postKey(vk, down: down)
        case "kc":  // macOS virtual key + modifiers (AirSync's own keyboard sheet): kc = 0...127, mods = [shift|ctrl|option|command|fn]
            guard !noKeys, let kc = (e["kc"] as? NSNumber)?.intValue, (0...127).contains(kc) else { return }
            var f = flags
            for m in (e["mods"] as? [String]) ?? [] {
                switch m {
                case "shift": f.insert(.maskShift)
                case "ctrl": f.insert(.maskControl)
                case "option": f.insert(.maskAlternate)
                case "command": f.insert(.maskCommand)
                case "fn": f.insert(.maskSecondaryFn)
                default: break
                }
            }
            for down in [true, false] {
                let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kc), keyDown: down)
                ev?.flags = f
                ev?.post(tap: .cghidEventTap)
            }
        case "g":   // multi-finger gesture from the phone, mapped to the Mac's own shortcuts (a gesture is not typing, so extend allows it too)
            guard let a = e["a"] as? String else { return }
            NSLog("CastInput: gesture %@ %@, cursor on cast display: %@", a, (e["d"] as? String) ?? "-", CGDisplayBounds(displayID).contains(currentPoint()) ? "yes" : "no")
            if a == "swipe" { keepCursorOnCastDisplay() }
            let arrowFlags: CGEventFlags = [.maskControl, .maskSecondaryFn]
            switch a {
            case "swipe":
                switch e["d"] as? String {
                case "up": postShortcut(126, arrowFlags)        // Mission Control        (Ctrl+Up)
                case "down": postShortcut(125, arrowFlags)      // Application windows    (Ctrl+Down)
                case "left": postShortcut(124, arrowFlags)      // next Space             (Ctrl+Right): content slides left
                case "right": postShortcut(123, arrowFlags)     // previous Space         (Ctrl+Left)
                default: break
                }
            case "spread": postShortcut(103, [])                // Show Desktop           (F11)
            case "pinch": openLaunchpad()
            default: break
            }
        case "t":   // typed text (from the phone's keyboard)
            guard !noKeys, let text = e["text"] as? String, !text.isEmpty, text.count <= 200 else { return }
            let utf16 = Array(text.utf16)
            for down in [true, false] {
                let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                utf16.withUnsafeBufferPointer { ev?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: $0.baseAddress) }
                ev?.flags = []
                ev?.post(tap: .cghidEventTap)
            }
        default: break
        }
    }

    private func postMove(_ p: CGPoint) {
        let type: CGEventType
        let button: CGMouseButton
        switch downButtons.first {
        case "l": type = .leftMouseDragged; button = .left
        case "r": type = .rightMouseDragged; button = .right
        case "m": type = .otherMouseDragged; button = .center
        default: type = .mouseMoved; button = .left
        }
        let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        ev?.flags = mouseFlags()
        ev?.post(tap: .cghidEventTap)
    }

    /// Modifiers for pointer events. Events made from the HID system state inherit whatever modifiers macOS thinks are held,
    /// and a Control flag turns a left click into a right click. Only the phone's own modifiers apply, and never Control.
    private func mouseFlags() -> CGEventFlags { flags.subtracting(.maskControl) }

    private func postButton(_ b: String, down: Bool, at p: CGPoint, count: Int) {
        let type: CGEventType
        let button: CGMouseButton
        switch b {
        case "r": type = down ? .rightMouseDown : .rightMouseUp; button = .right
        case "m": type = down ? .otherMouseDown : .otherMouseUp; button = .center
        default: type = down ? .leftMouseDown : .leftMouseUp; button = .left
        }
        let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        ev?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        if b == "l", let inherited = ev?.flags, inherited.contains(.maskControl) {
            NSLog("CastInput: left click arrived with Control held, cleared it so it stays a left click")
        }
        ev?.flags = mouseFlags()
        ev?.post(tap: .cghidEventTap)
    }

    /// Space switching (Ctrl+Arrow) lands on the display under the cursor, and tapping a phone edge never moves the cursor.
    /// If the cursor is elsewhere, park it in the middle of the cast display first so the shortcut hits the right display.
    private func keepCursorOnCastDisplay() {
        let b = CGDisplayBounds(displayID)
        guard !b.contains(currentPoint()) else { return }
        CGWarpMouseCursorPosition(CGPoint(x: b.midX, y: b.midY))
    }

    /// A key press with fixed modifiers, independent of whatever modifiers the phone is holding.
    private func postShortcut(_ vk: CGKeyCode, _ f: CGEventFlags) {
        for down in [true, false] {
            let ev = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down)
            ev?.flags = f
            ev?.post(tap: .cghidEventTap)
        }
    }

    /// Launchpad has no default shortcut. macOS 26 replaced it with the Apps app, so try both.
    private func openLaunchpad() {
        for path in ["/System/Applications/Launchpad.app", "/System/Applications/Apps.app"]
        where FileManager.default.fileExists(atPath: path) {
            DispatchQueue.main.async { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            return
        }
    }

    private func postKey(_ vk: CGKeyCode, down: Bool) {
        let ev = CGEvent(keyboardEventSource: source, virtualKey: vk, keyDown: down)
        ev?.flags = flags
        ev?.post(tap: .cghidEventTap)
    }

    // DOM `code` -> macOS virtual key code (ANSI)
    static let keyCodes: [String: CGKeyCode] = [
        "KeyA": 0, "KeyS": 1, "KeyD": 2, "KeyF": 3, "KeyH": 4, "KeyG": 5, "KeyZ": 6, "KeyX": 7, "KeyC": 8, "KeyV": 9, "KeyB": 11,
        "KeyQ": 12, "KeyW": 13, "KeyE": 14, "KeyR": 15, "KeyY": 16, "KeyT": 17, "Digit1": 18, "Digit2": 19, "Digit3": 20, "Digit4": 21,
        "Digit6": 22, "Digit5": 23, "Equal": 24, "Digit9": 25, "Digit7": 26, "Minus": 27, "Digit8": 28, "Digit0": 29, "BracketRight": 30,
        "KeyO": 31, "KeyU": 32, "BracketLeft": 33, "KeyI": 34, "KeyP": 35, "Enter": 36, "KeyL": 37, "KeyJ": 38, "Quote": 39, "KeyK": 40,
        "Semicolon": 41, "Backslash": 42, "Comma": 43, "Slash": 44, "KeyN": 45, "KeyM": 46, "Period": 47, "Tab": 48, "Space": 49,
        "Backquote": 50, "Backspace": 51, "Escape": 53, "MetaRight": 54, "MetaLeft": 55, "ShiftLeft": 56, "CapsLock": 57, "AltLeft": 58,
        "ControlLeft": 59, "ShiftRight": 60, "AltRight": 61, "ControlRight": 62, "Delete": 117, "Home": 115, "End": 119,
        "PageUp": 116, "PageDown": 121, "ArrowLeft": 123, "ArrowRight": 124, "ArrowDown": 125, "ArrowUp": 126,
        "F1": 122, "F2": 120, "F3": 99, "F4": 118, "F5": 96, "F6": 97, "F7": 98, "F8": 100, "F9": 101, "F10": 109, "F11": 103, "F12": 111,
    ]

    static let modifierFlag: [String: CGEventFlags] = [
        "ShiftLeft": .maskShift, "ShiftRight": .maskShift, "ControlLeft": .maskControl, "ControlRight": .maskControl,
        "AltLeft": .maskAlternate, "AltRight": .maskAlternate, "MetaLeft": .maskCommand, "MetaRight": .maskCommand,
    ]
}
