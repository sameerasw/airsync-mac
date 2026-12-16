//
//  CastManager.swift
//  airsync-mac
//
//  Mac screen -> phone. The phone asks (castRequest), the Mac asks the person at the Mac (every session, nothing is remembered),
//  then streams H.264 over the existing encrypted socket and, only if allowed, applies the phone's touch as mouse / keys.
//
//  Wire (all inside the normal {"type":..., "data":{...}} envelope):
//    phone -> Mac   castRequest {codecs?:["h265","h264"], mode:"share"|"extend", maxW?, maxH?, fps?, control?:Bool, w?, h?}   (extend: w,h = the phone's screen in pixels)
//    Mac  -> phone  castStart   {mode, codec:"h264"|"h265", w, h, srcW, srcH, fps, control:Bool}
//    Mac  -> phone  BINARY frame (AES-GCM sealed like the text messages): [0x56][flags: bit0 key, bit1 H.265][u16 w][u16 h][Annex B data]
//    Mac  -> phone  castState   {control:Bool, why?:String}     (control granted / revoked / accessibility missing)
//    either way     castStop    {why}
//    phone -> Mac   castKey     {}                               (send me a key frame)
//    phone -> Mac   castInput   {k:"m"|"k"|"kc"|"t", ...}        (see CastInput)
//    phone -> Mac   castConfig  {fps?, maxW?, maxH?, quality?:"low"|"balanced"|"high", audio?:Bool, display?:Int, key?:true}   (live, no restart)
//    phone -> Mac   castSources {}                              (list my displays)
//    Mac  -> phone  castNote    {sources?, current?, locked?, srcW?, srcH?, w?, h?, fps?, display?}
//    Mac  -> phone  BINARY audio [0x41][s16le stereo 48 kHz], same AES-GCM sealing, only while audio is on
//    castRequest also takes: hidpi?:Bool (extend: w,h are POINTS, pixels are 2x), quality?, audio?, display? (share)
//

import Foundation
import AppKit
import CoreGraphics

final class CastManager {
    static let shared = CastManager()
    private init() {}

    private let capture = CastCapture()
    private let input = CastInput()
    private let stateLock = NSLock()
    private var _active = false
    private var _control = false
    private var starting = false
    private var indicator: CastIndicator?
    private var vdisplay: CastVirtualDisplay?
    private var mode = "share"

    // ---- outgoing frames: a serial queue, drop-on-congestion, adaptive bitrate
    private let sendQ = DispatchQueue(label: "airsync.cast.send", qos: .userInteractive)
    private let netLock = NSLock()
    private var pendingFrames = 0
    private var waitingKey = false          // a frame was dropped: the phone cannot use deltas until the next key frame
    private var writeEWMA = 0.0             // seconds per socket write
    private var dropsSinceAdjust = 0
    private var goodChecks = 0
    private var bitrate = 0, minBitrate = 0, maxBitrate = 0
    private var lastAdjust = Date()
    private var lastKeyAsk = Date.distantPast
    private var useHEVC = false
    private var phoneCodecs: [String] = ["h264"]

    // ---- live session settings (changed by castConfig)
    private var curDisplay: CGDirectDisplayID = 0
    private var curSrcW = 0, curSrcH = 0
    private var curMaxW = 1600, curMaxH = 1000, curFps = 30
    private var qualityScale = 1.0
    private var restarts = 0
    private var lastRestartAt = Date.distantPast
    private var lastFrameAt = Date()            // guarded by netLock
    private var watchdog: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var wantHiDPI = false
    private var wantAudio = false
    private var requestedDisplay: CGDirectDisplayID?
    private var audioPending = 0                // guarded by netLock; separate from video so sound never makes video drop

    var isActive: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _active }
    var controlOn: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _control }

    // MARK: request from the phone

    func handleRequest(_ d: [String: Any]) {
        if isActive || starting { send("castStop", ["why": "busy"]); return }
        let phone = AppState.shared.device?.name ?? "Your phone"
        let wantsControl = (d["control"] as? Bool) ?? false
        let maxW = min(3840, max(320, (d["maxW"] as? Int) ?? 1600))
        let maxH = min(3840, max(240, (d["maxH"] as? Int) ?? 1000))
        let fps = min(60, max(5, (d["fps"] as? Int) ?? 30))
        phoneCodecs = (d["codecs"] as? [String]) ?? ["h264"]
        wantHiDPI = (d["hidpi"] as? Bool) ?? false
        wantAudio = (d["audio"] as? Bool) ?? false
        qualityScale = CastManager.qualityScale(d["quality"] as? String)
        requestedDisplay = (d["display"] as? Int).flatMap { CGDirectDisplayID(exactly: $0) }
        let extend = (d["mode"] as? String) == "extend"
        let extW = (d["w"] as? Int) ?? 0, extH = (d["h"] as? Int) ?? 0
        if extend && !((320...3840).contains(extW) && (240...3840).contains(extH)) { send("castStop", ["why": "bad-size"]); return }
        starting = true
        DispatchQueue.main.async {
            let choice = self.askConsent(phone: phone, wantsControl: wantsControl, extend: extend)
            guard choice != .deny else {
                self.starting = false
                self.send("castStop", ["why": "denied"])
                return
            }
            self.begin(maxW: maxW, maxH: maxH, fps: fps, control: choice == .viewAndControl, phone: phone, extend: extend, extW: extW, extH: extH)
        }
    }

    private enum Consent { case deny, view, viewAndControl }

    /// The phone is already paired (encrypted socket), so by default its cast requests are allowed without a prompt, on any network.
    /// The small "Casting" window still shows and its Control switch still revokes control instantly.
    /// To bring the prompt back:  defaults write <bundle id> castAlwaysAllow -bool false
    private static var alwaysAllow: Bool {
        UserDefaults.standard.object(forKey: "castAlwaysAllow") as? Bool ?? true
    }

    private func askConsent(phone: String, wantsControl: Bool, extend: Bool) -> Consent {
        if CastManager.alwaysAllow { return wantsControl ? .viewAndControl : .view }
        let a = NSAlert()
        a.messageText = extend ? "\(phone) wants to be a second screen for your Mac" : "\(phone) wants to see your Mac screen"
        a.informativeText = extend
            ? "AirSync will add an extra display that only the phone shows. If you allow control, the phone can click and drag on that display only (no keyboard). You can stop at any time from the small \"Casting\" window."
            : wantsControl
            ? "It also asks to control your mouse and keyboard. You can stop or take control back at any time from the small \"Casting\" window."
            : "It will only watch. You can stop at any time from the small \"Casting\" window."
        a.alertStyle = .warning
        if wantsControl {
            a.addButton(withTitle: "Allow view + control")
            a.addButton(withTitle: "Allow view only")
            a.addButton(withTitle: "Deny")
        } else {
            a.addButton(withTitle: "Allow view only")
            a.addButton(withTitle: "Deny")
        }
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        if wantsControl {
            switch r {
            case .alertFirstButtonReturn: return .viewAndControl
            case .alertSecondButtonReturn: return .view
            default: return .deny
            }
        }
        return r == .alertFirstButtonReturn ? .view : .deny
    }

    // MARK: start / stop

    private func begin(maxW: Int, maxH: Int, fps: Int, control: Bool, phone: String, extend: Bool, extW: Int, extH: Int) {
        mode = extend ? "extend" : "share"
        if extend {
            guard CastCapture.hasPermission() || CGRequestScreenCaptureAccess() else {
                starting = false; send("castStop", ["why": "permission"]); CastManager.openScreenRecordingSettings(); return
            }
            CastVirtualDisplay.create(width: extW, height: extH, hiDPI: wantHiDPI, onGone: { [weak self] in self?.stop(why: "display-gone", notifyPhone: true) }) { [weak self] vd, why in
                guard let self = self else { return }
                guard let vd = vd else { self.starting = false; self.send("castStop", ["why": why ?? "backend"]); return }
                self.vdisplay = vd
                let px = vd.pixelScale
                self.startStream(display: vd.displayID, srcW: vd.width * px, srcH: vd.height * px, maxW: maxW, maxH: maxH, fps: fps, control: control, phone: phone, extend: true)
            }
            return
        }
        let display = (requestedDisplay.flatMap { CastManager.activeDisplays().contains($0) ? $0 : nil }) ?? CGMainDisplayID()
        let (sw, sh) = CastManager.pixelSize(display)
        startStream(display: display, srcW: sw, srcH: sh, maxW: maxW, maxH: maxH, fps: fps, control: control, phone: phone, extend: false)
    }

    private func startStream(display: CGDirectDisplayID, srcW: Int, srcH: Int, maxW: Int, maxH: Int, fps: Int, control: Bool, phone: String, extend: Bool) {
        curDisplay = display; curSrcW = srcW; curSrcH = srcH; curMaxW = maxW; curMaxH = maxH; curFps = fps; restarts = 0
        useHEVC = phoneCodecs.contains("h265") && CastCapture.hevcHardwareOK
        let (w, h, startRate) = planStream()
        netLock.lock()
        pendingFrames = 0; audioPending = 0; waitingKey = false; writeEWMA = 0; dropsSinceAdjust = 0; goodChecks = 0; lastAdjust = Date(); lastFrameAt = Date()
        netLock.unlock()

        capture.onFrame = { [weak self] data, key, hevc, fw, fh in self?.enqueue(data, key: key, hevc: hevc, w: fw, h: fh) }
        capture.onAudio = { [weak self] pcm in self?.enqueueAudio(pcm) }
        capture.onEnded = { [weak self] why in self?.captureEnded(why) }

        capture.start(displayID: display, config: CastEncoderConfig(width: w, height: h, fps: fps, bitrate: startRate, keyIntervalMs: 2000, hevc: useHEVC)) { [weak self] ok, why in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.starting = false
                guard ok else {
                    self.vdisplay?.close(); self.vdisplay = nil
                    self.send("castStop", ["why": why ?? "other"])
                    if why == "permission" { CastManager.openScreenRecordingSettings() }
                    return
                }
                var granted = control
                var controlWhy: String?
                if granted && !CastInput.accessibilityGranted(prompt: true) { granted = false; controlWhy = "accessibility" }
                self.stateLock.lock(); self._active = true; self._control = granted; self.stateLock.unlock()
                self.input.begin(displayID: display, noKeys: extend)
                self.capture.setAudio(self.wantAudio)
                self.startWatching()
                self.indicator = CastIndicator(phone: phone, control: granted,
                                               onStop: { [weak self] in self?.stop(why: "mac", notifyPhone: true) },
                                               onControl: { [weak self] on in self?.setControl(on) })
                self.indicator?.show()
                var start: [String: Any] = ["mode": self.mode, "codec": self.useHEVC ? "h265" : "h264", "w": w, "h": h, "srcW": srcW, "srcH": srcH, "fps": fps, "control": granted,
                                            "sharp": (self.vdisplay?.pixelScale ?? 1) > 1, "locked": CastManager.screenLocked,
                                            "audio": ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 13, minorVersion: 0, patchVersion: 0))]
                if let cw = controlWhy { start["why"] = cw }
                self.send("castStart", start)
            }
        }
    }

    func setControl(_ on: Bool) {
        guard isActive else { return }
        var granted = on
        var why: String?
        if on && !CastInput.accessibilityGranted(prompt: true) { granted = false; why = "accessibility" }
        if !granted { input.releaseAll() }
        stateLock.lock(); _control = granted; stateLock.unlock()
        DispatchQueue.main.async { self.indicator?.setControl(granted) }
        var d: [String: Any] = ["control": granted]
        if let why = why { d["why"] = why }
        send("castState", d)
    }

    func stop(why: String, notifyPhone: Bool) {
        stateLock.lock()
        let was = _active
        _active = false; _control = false
        stateLock.unlock()
        starting = false
        DispatchQueue.main.async { self.vdisplay?.close(); self.vdisplay = nil }
        if !was { return }
        input.end()
        stopWatching()
        capture.onFrame = nil
        capture.onAudio = nil
        capture.onEnded = nil
        capture.setAudio(false)
        capture.stop()
        DispatchQueue.main.async { self.indicator?.close(); self.indicator = nil }
        if notifyPhone { send("castStop", ["why": why]) }
    }

    // MARK: planning, live config, display switching

    static func qualityScale(_ q: String?) -> Double {
        switch q { case "low": return 0.5; case "high": return 1.6; default: return 1.0 }
    }

    static func activeDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    static func pixelSize(_ id: CGDirectDisplayID) -> (Int, Int) {
        let b = CGDisplayBounds(id)
        var scale = 1.0
        if let m = CGDisplayCopyDisplayMode(id), m.width > 0 { scale = Double(m.pixelWidth) / Double(m.width) }
        return (max(16, Int(b.width * scale) & ~1), max(16, Int(b.height * scale) & ~1))
    }

    /// (w, h, startBitrate) for the current source / limits / quality / codec. Also resets the adaptive-bitrate bounds.
    private func planStream() -> (Int, Int, Int) {
        let k = min(1.0, min(Double(curMaxW) / Double(max(1, curSrcW)), Double(curMaxH) / Double(max(1, curSrcH))))
        let w = max(16, Int(Double(curSrcW) * k) & ~1), h = max(16, Int(Double(curSrcH) * k) & ~1)
        // H.265 needs about 60% of the bits of H.264 for the same picture
        let base = Double(min(14_000_000, max(1_500_000, w * h * curFps / 10))) * qualityScale
        let rate = max(800_000, Int(useHEVC ? base * 0.6 : base))
        netLock.lock()
        bitrate = rate; minBitrate = rate / 5; maxBitrate = rate * 2
        netLock.unlock()
        return (w, h, rate)
    }

    /// castConfig {fps?, maxW?, maxH?, quality?: low|balanced|high, audio?: Bool, display?: id, key?: true}
    func handleConfig(_ d: [String: Any]) {
        guard isActive else { return }
        if let a = d["audio"] as? Bool { capture.setAudio(a) }
        if d["key"] as? Bool == true { capture.requestKeyFrame() }
        if let id = d["display"] as? Int, let did = CGDirectDisplayID(exactly: id), mode == "share", did != curDisplay {
            DispatchQueue.main.async { self.switchDisplay(did) }
            return
        }
        DispatchQueue.main.async {
            var changed = false
            if let f = d["fps"] as? Int { self.curFps = min(60, max(5, f)); changed = true }
            if let v = d["maxW"] as? Int { self.curMaxW = min(3840, max(320, v)); changed = true }
            if let v = d["maxH"] as? Int { self.curMaxH = min(3840, max(240, v)); changed = true }
            if let q = d["quality"] as? String { self.qualityScale = CastManager.qualityScale(q); changed = true }
            if changed { self.applyPlan() }
        }
    }

    private func applyPlan() {
        let (w, h, rate) = planStream()
        capture.reconfigure(width: w, height: h, fps: curFps, bitrate: rate)
        send("castNote", ["w": w, "h": h, "fps": curFps])
    }

    private func switchDisplay(_ id: CGDirectDisplayID) {
        guard isActive, CastManager.activeDisplays().contains(id), id != vdisplay?.displayID else { return }
        let (sw, sh) = CastManager.pixelSize(id)
        curDisplay = id; curSrcW = sw; curSrcH = sh
        let (w, h, rate) = planStream()
        capture.stop()
        capture.start(displayID: id, config: CastEncoderConfig(width: w, height: h, fps: curFps, bitrate: rate, keyIntervalMs: 2000, hevc: useHEVC)) { [weak self] ok, why in
            guard let self = self else { return }
            DispatchQueue.main.async {
                if ok { self.input.begin(displayID: id, noKeys: false); self.send("castNote", ["srcW": sw, "srcH": sh, "display": Int(id), "w": w, "h": h]) }
                else { self.stop(why: why ?? "other", notifyPhone: true) }
            }
        }
    }

    /// castSources -> castNote {sources:[{id,name,w,h,main}]}
    func handleSources() {
        DispatchQueue.main.async {
            var items: [[String: Any]] = []
            for id in CastManager.activeDisplays() where id != self.vdisplay?.displayID {
                let name = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }?.localizedName ?? "Display \(id)"
                let (w, h) = CastManager.pixelSize(id)
                items.append(["id": Int(id), "name": name, "w": w, "h": h, "main": id == CGMainDisplayID()])
            }
            self.send("castNote", ["sources": items, "current": Int(self.curDisplay)])
        }
    }

    /// The capture ended on its own. A vanished source is retried (up to 3 times); a permission or encoder failure ends the cast.
    private func captureEnded(_ why: String) {
        guard isActive else { return }
        guard why == "source-gone", restarts < 3 else { stop(why: why, notifyPhone: true); return }
        restarts += 1
        lastRestartAt = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.isActive else { return }
            if CastManager.activeDisplays().contains(self.curDisplay) {
                self.restartSame()
            } else if self.mode == "extend" {
                self.stop(why: "display-gone", notifyPhone: true)
            } else {
                self.switchDisplay(CGMainDisplayID())
            }
        }
    }

    private func restartSame() {
        let (w, h, rate) = planStream()
        capture.stop()
        capture.start(displayID: curDisplay, config: CastEncoderConfig(width: w, height: h, fps: curFps, bitrate: rate, keyIntervalMs: 2000, hevc: useHEVC)) { [weak self] ok, why in
            if !ok { DispatchQueue.main.async { self?.stop(why: why ?? "other", notifyPhone: true) } }
        }
    }

    // MARK: lock note, display changes, stall watchdog

    static var screenLocked = false

    private func startWatching() {
        stopWatching()
        netLock.lock(); lastFrameAt = Date(); netLock.unlock()
        let dc = DistributedNotificationCenter.default()
        let lock = dc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            CastManager.screenLocked = true; self?.send("castNote", ["locked": true])
        }
        let unlock = dc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            CastManager.screenLocked = false; self?.send("castNote", ["locked": false]); self?.capture.requestKeyFrame()
        }
        let screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensChanged()
        }
        observers = [(dc, lock), (dc, unlock), (NotificationCenter.default, screens)]
        // a still screen sends nothing, so a quiet stream is normal; resend the last picture every 2 s so the phone never thinks it is dead
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isActive else { return }
            self.netLock.lock(); let quiet = Date().timeIntervalSince(self.lastFrameAt)
            self.netLock.unlock()
            if quiet > 2.0 { self.capture.requestKeyFrame() }
            if self.restarts > 0, Date().timeIntervalSince(self.lastRestartAt) > 10, quiet < 2.0 { self.restarts = 0 }
        }
    }

    private func stopWatching() {
        let tidy = { [self] in
            for (c, o) in observers { c.removeObserver(o) }
            observers = []
            watchdog?.invalidate(); watchdog = nil
        }
        if Thread.isMainThread { tidy() } else { DispatchQueue.main.async { tidy() } }
    }

    private func screensChanged() {
        guard isActive else { return }
        if !CastManager.activeDisplays().contains(curDisplay) {
            if mode == "extend" { stop(why: "display-gone", notifyPhone: true) } else { switchDisplay(CGMainDisplayID()) }
            return
        }
        let (sw, sh) = CastManager.pixelSize(curDisplay)
        if sw != curSrcW || sh != curSrcH {
            curSrcW = sw; curSrcH = sh
            applyPlan()
            send("castNote", ["srcW": sw, "srcH": sh])
        }
    }

    // MARK: from the phone

    func handleKeyFrameRequest() { if isActive { capture.requestKeyFrame() } }

    func handleInput(_ d: [String: Any]) {
        guard isActive, controlOn else { return }          // input is dropped unless the person at the Mac allowed it
        input.handle(d)
    }

    // MARK: frames out

    private func enqueue(_ data: Data, key: Bool, hevc: Bool, w: Int, h: Int) {
        netLock.lock()
        lastFrameAt = Date()
        if !key && (waitingKey || pendingFrames >= 4) {      // the link is behind: never queue stale deltas, resync on a fresh key frame
            waitingKey = true
            dropsSinceAdjust += 1
            let ask = Date().timeIntervalSince(lastKeyAsk) > 0.5
            if ask { lastKeyAsk = Date() }
            netLock.unlock()
            if ask { capture.requestKeyFrame() }
            return
        }
        if key { waitingKey = false }
        pendingFrames += 1
        netLock.unlock()

        sendQ.async { [weak self] in
            guard let self = self else { return }
            var f = Data(capacity: data.count + 6)
            f.append(0x56)
            f.append((key ? 1 : 0) | (hevc ? 2 : 0))
            f.append(UInt8((w >> 8) & 0xff)); f.append(UInt8(w & 0xff))
            f.append(UInt8((h >> 8) & 0xff)); f.append(UInt8(h & 0xff))
            f.append(data)
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = WebSocketServer.shared.sendBinaryToFirstAvailable(f)
            let dt = CFAbsoluteTimeGetCurrent() - t0
            self.netLock.lock()
            self.pendingFrames = max(0, self.pendingFrames - 1)
            self.writeEWMA = self.writeEWMA == 0 ? dt : self.writeEWMA * 0.8 + dt * 0.2
            self.netLock.unlock()
            self.adaptBitrate()
        }
    }

    /// Mac sound -> phone: [0x41][s16le stereo 48 kHz], sealed like the video. Dropped (never queued) when the link is behind.
    private func enqueueAudio(_ pcm: Data) {
        netLock.lock()
        if audioPending >= 8 { netLock.unlock(); return }
        audioPending += 1
        netLock.unlock()
        sendQ.async { [weak self] in
            var f = Data(capacity: pcm.count + 1)
            f.append(0x41); f.append(pcm)
            _ = WebSocketServer.shared.sendBinaryToFirstAvailable(f)
            self?.netLock.lock(); self?.audioPending = max(0, (self?.audioPending ?? 1) - 1); self?.netLock.unlock()
        }
    }

    /// Once a second: congestion (slow writes or drops) -> 25% fewer bits; a calm link for 4 checks -> 10% more, up to twice the starting rate.
    private func adaptBitrate() {
        netLock.lock()
        guard isActive, Date().timeIntervalSince(lastAdjust) >= 1.0 else { netLock.unlock(); return }
        lastAdjust = Date()
        var next = bitrate
        if writeEWMA > 0.030 || dropsSinceAdjust > 0 {
            next = max(minBitrate, bitrate * 3 / 4); goodChecks = 0
        } else if writeEWMA < 0.008 {
            goodChecks += 1
            if goodChecks >= 4 { next = min(maxBitrate, bitrate * 11 / 10); goodChecks = 0 }
        }
        dropsSinceAdjust = 0
        let changed = next != bitrate
        bitrate = next
        netLock.unlock()
        if changed { capture.setBitrate(next) }
    }

    // MARK: helpers

    private func send(_ type: String, _ data: [String: Any], quiet: Bool = false) {
        guard let json = try? JSONSerialization.data(withJSONObject: ["type": type, "data": data], options: []) else { return }
        let ok = WebSocketServer.shared.sendDataToFirstAvailable(json)
        if !ok && !quiet { print("[cast] could not send \(type): no primary session") }
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Small always-on-top window: who is watching, a Control switch (instant revoke) and Stop.
final class CastIndicator: NSObject {
    private let panel: NSPanel
    private let toggle: NSButton
    private let onControl: (Bool) -> Void

    init(phone: String, control: Bool, onStop: @escaping () -> Void, onControl: @escaping (Bool) -> Void) {
        self.onControl = onControl
        let label = NSTextField(labelWithString: "Casting to \(phone)")
        label.font = .systemFont(ofSize: 12, weight: .medium)
        toggle = NSButton(checkboxWithTitle: "Control", target: nil, action: nil)
        toggle.state = control ? .on : .off
        let stop = NSButton(title: "Stop", target: nil, action: nil)
        stop.bezelStyle = .rounded
        let stack = NSStackView(views: [label, toggle, stop])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 330, height: 40),
                        styleMask: [.titled, .utilityWindow, .hudWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "Casting"
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = stack
        super.init()
        toggle.target = self; toggle.action = #selector(toggled)
        self.stopHandler = onStop
        stop.target = self; stop.action = #selector(stopTapped)
    }

    private var stopHandler: (() -> Void)?
    @objc private func toggled() { onControl(toggle.state == .on) }
    @objc private func stopTapped() { stopHandler?() }
    func setControl(_ on: Bool) { toggle.state = on ? .on : .off }
    func show() {
        if let s = NSScreen.main { panel.setFrameTopLeftPoint(NSPoint(x: s.visibleFrame.midX - 165, y: s.visibleFrame.maxY - 8)) }
        panel.orderFrontRegardless()
    }
    func close() { panel.orderOut(nil); panel.close() }
}
