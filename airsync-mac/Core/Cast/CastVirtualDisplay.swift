//
//  CastVirtualDisplay.swift
//  airsync-mac
//
//  "Extend": makes ONE virtual display (a second monitor that does not exist) and keeps it for the length of a cast.
//  Uses the private CGVirtualDisplay classes (see CGVirtualDisplayPrivate.h): not public API, can break in any macOS update,
//  and an app that uses them cannot go on the Mac App Store. If creation fails the caller tells the phone and nothing else is affected.
//  The display disappears when this object is released or the app quits/crashes, so no ghost display is left behind.
//  Ported from Klink's klink-vdisplay helper (in-process, 1x mode, placed to the right of the real desktop). NOT compiled by the author.
//

import Foundation
import CoreGraphics

final class CastVirtualDisplay {
    private var display: CGVirtualDisplay?
    private(set) var displayID: CGDirectDisplayID = 0
    let width: Int
    let height: Int
    var onGone: (() -> Void)?
    fileprivate var sharpModeSet = false
    /// pixels per point of the mode the display is really in (2 = sharp text on)
    var pixelScale: Int {
        guard let m = CGDisplayCopyDisplayMode(displayID), m.width > 0 else { return 1 }
        return max(1, min(4, Int((Double(m.pixelWidth) / Double(m.width)).rounded())))
    }

    private init(width: Int, height: Int) { self.width = width; self.height = height }

    /// Creates the display, waits until the system really shows it at width x height, puts it right of the real desktop, then calls `done`.
    /// Call on the main thread. `done(display, why)`: why = "bad-size" | "backend" | "timeout".
    static func create(width: Int, height: Int, hiDPI: Bool = false, name: String = "AirSync Display",
                       onGone: @escaping () -> Void,
                       done: @escaping (CastVirtualDisplay?, String?) -> Void) {
        let w = width & ~1, h = height & ~1
        guard (64...7680).contains(w), (64...7680).contains(h) else { done(nil, "bad-size"); return }
        let me = CastVirtualDisplay(width: w, height: h)
        me.onGone = onGone

        let desc = CGVirtualDisplayDescriptor()
        desc.queue = DispatchQueue.main
        desc.name = name
        desc.maxPixelsWide = UInt32(max(w, h, 3840))
        desc.maxPixelsHigh = UInt32(max(w, h, 3840))
        desc.sizeInMillimeters = CGSize(width: Double(w) * 25.4 / 110.0, height: Double(h) * 25.4 / 110.0)
        desc.vendorID = 0x4153          // "AS"
        desc.productID = 0x0001
        desc.serialNum = 1
        desc.terminationHandler = { [weak me] _, _ in DispatchQueue.main.async { me?.onGone?() } }

        guard let d = CGVirtualDisplay(descriptor: desc) else { done(nil, "backend"); return }
        // Sharp text (hiDPI): apps lay out in w x h POINTS while the display keeps 2w x 2h PIXELS. Falls back to the plain 1x mode if macOS does not offer it.
        var sharp = false
        if hiDPI && w * 2 <= Int(desc.maxPixelsWide) && h * 2 <= Int(desc.maxPixelsHigh) {
            let hs = CGVirtualDisplaySettings()
            hs.hiDPI = 1
            hs.modes = [CGVirtualDisplayMode(width: UInt32(w * 2), height: UInt32(h * 2), refreshRate: 60),
                        CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 60)]
            sharp = d.apply(hs)
        }
        if !sharp {
            let settings = CGVirtualDisplaySettings()
            settings.hiDPI = 0          // 1x: points are pixels, so what is streamed is exactly w x h
            settings.modes = [CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 60)]
            guard d.apply(settings) else { done(nil, "backend"); return }
        }
        me.display = d
        me.displayID = d.displayID

        // Poll (never block the main queue: the display is delivered on it) for up to 3 s.
        var tries = 0
        func poll() {
            if sharp && !me.sharpModeSet && CastVirtualDisplay.active().contains(me.displayID) {
                let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
                if let all = CGDisplayCopyAllDisplayModes(me.displayID, opts) as? [CGDisplayMode],
                   let m = all.first(where: { $0.width == w && $0.height == h && $0.pixelWidth == w * 2 && $0.pixelHeight == h * 2 }) {
                    me.sharpModeSet = CGDisplaySetDisplayMode(me.displayID, m, nil) == .success
                }
            }
            if CastVirtualDisplay.active().contains(me.displayID) {
                let b = CGDisplayBounds(me.displayID)
                if Int(b.width) == w && Int(b.height) == h {
                    _ = me.placeRightOfDesktop()
                    done(me, nil); return
                }
            }
            tries += 1
            if tries >= 60 { me.close(); done(nil, "timeout"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
        }
        poll()
    }

    func close() {
        onGone = nil
        display = nil           // releasing the object removes the display
    }

    private static func active() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    /// Touches the outer right edge of the real displays, top-aligned, so it never overlaps one.
    private func placeRightOfDesktop() -> Bool {
        let others = CastVirtualDisplay.active().filter { $0 != displayID }
        var u: CGRect?
        for id in others { let b = CGDisplayBounds(id); u = u.map { $0.union(b) } ?? b }
        guard let desk = u else { return true }
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { return false }
        if CGConfigureDisplayOrigin(c, displayID, Int32(desk.maxX), Int32(desk.minY)) != .success {
            CGCancelDisplayConfiguration(c); return false
        }
        return CGCompleteDisplayConfiguration(c, .forSession) == .success
    }
}
