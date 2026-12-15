//
//  LazyFileDrag.swift
//  AirSync
//

import AppKit

/// Drag payload whose file doesn't exist yet. Drop targets that ask for the file wait until it's ready.
final class LazyFilePasteboardItem: NSObject, NSPasteboardWriting, @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchGroup()
    private var fileURL: URL?
    private var isReady = false
    private let offersImageData: Bool
    private let expectedURL: URL

    init(offersImageData: Bool, expectedURL: URL) {
        self.offersImageData = offersImageData
        self.expectedURL = expectedURL
        super.init()
        ready.enter()
    }

    func complete(_ url: URL?) {
        lock.withLock {
            fileURL = url
            isReady = true
        }
        ready.leave()
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        offersImageData ? [.fileURL, .png] : [.fileURL]
    }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        .promised
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        let isReadyNow = lock.withLock { isReady }
        // While the button is down the target is only hovering: answer with the final path so it
        // accepts the drop, and only block once the button is released.
        if !isReadyNow && NSEvent.pressedMouseButtons != 0 {
            return type == .fileURL ? (expectedURL as NSURL).pasteboardPropertyList(forType: .fileURL) : nil
        }
        guard ready.wait(timeout: .now() + 60) == .success, let url = lock.withLock({ fileURL }) else { return nil }
        switch type {
        case .fileURL: return (url as NSURL).pasteboardPropertyList(forType: .fileURL)
        case .png: return try? Data(contentsOf: url)
        default: return nil
        }
    }
}

/// Starts a drag immediately with a spinner, then swaps in a thumbnail once the file is produced.
/// With a lead image the drag starts at the on-phone item size and eases down to a compact tile.
final class LazyFileDragger: NSObject, NSDraggingSource {
    struct Lead {
        let image: NSImage
        let startSize: CGFloat
    }

    private static let restingSize: CGFloat = 96
    private static let morphDuration: TimeInterval = 0.3

    private var timer: Timer?
    private var awayTimer: Timer?
    private static let awayDistance: CGFloat = 80
    private var spinnerAngle: CGFloat = 0
    private let spinnerSize = NSSize(width: 64, height: 64)

    func begin(
        in view: NSView,
        event: NSEvent,
        offersImageData: Bool,
        expectedURL: URL,
        lead: Lead? = nil,
        produce: @escaping (@escaping @Sendable (URL?) -> Void) -> Void
    ) {
        let payload = LazyFilePasteboardItem(offersImageData: offersImageData, expectedURL: expectedURL)
        let item = NSDraggingItem(pasteboardWriter: payload)
        let origin = view.convert(event.locationInWindow, from: nil)
        let initialSize = lead.map { NSSize(width: $0.startSize, height: $0.startSize) } ?? spinnerSize
        let initialImage = lead.map { Self.tile(image: $0.image, size: $0.startSize, angle: nil) } ?? Self.spinnerImage(angle: 0, size: spinnerSize)
        item.setDraggingFrame(
            NSRect(x: origin.x - initialSize.width / 2, y: origin.y - initialSize.height / 2, width: initialSize.width, height: initialSize.height),
            contents: initialImage
        )

        let session = view.beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false

        spinnerAngle = 0
        timer?.invalidate()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let state = ProduceState()

        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak session] timer in
            MainActor.assumeIsolated {
                guard let self, let session else { timer.invalidate(); return }
                self.spinnerAngle += 0.2
                let progress = min(1, (ProcessInfo.processInfo.systemUptime - startedAt) / Self.morphDuration)
                let eased = 1 - pow(1 - progress, 3)

                if state.isFinished && progress >= 1 {
                    timer.invalidate()
                    self.update(session) { size in state.url.map { Self.preview(for: $0, maxEdge: 140) } ?? Self.failureImage(size: size) }
                    return
                }
                if let lead {
                    let size = lead.startSize + (Self.restingSize - lead.startSize) * eased
                    self.update(session) { _ in Self.tile(image: lead.image, size: size, angle: state.isFinished ? nil : self.spinnerAngle) }
                } else if state.isFinished {
                    timer.invalidate()
                    self.update(session) { size in state.url.map { Self.preview(for: $0, maxEdge: 140) } ?? Self.failureImage(size: size) }
                } else {
                    self.update(session) { size in Self.spinnerImage(angle: self.spinnerAngle, size: size) }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        awayTimer?.invalidate()
        awayTimer = nil
        if let windowFrame = view.window?.frame {
            let zone = windowFrame.insetBy(dx: -Self.awayDistance, dy: -Self.awayDistance)
            let away = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard !zone.contains(NSEvent.mouseLocation) else { return }
                    timer.invalidate()
                    self?.awayTimer = nil
                    MirrorDockController.current?.tuckAwayAfterDragOut()
                }
            }
            RunLoop.main.add(away, forMode: .common)
            awayTimer = away
        }

        produce { url in
            payload.complete(url)
            DispatchQueue.main.async {
                state.url = url
                state.isFinished = true
            }
        }
    }

    private final class ProduceState {
        var url: URL?
        var isFinished = false
    }

    private func update(_ session: NSDraggingSession, image: (NSSize) -> NSImage) {
        session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            let current = item.draggingFrame
            let next = image(current.size)
            let size = next.size
            let frame = NSRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2, width: size.width, height: size.height)
            item.setDraggingFrame(frame, contents: next)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        timer?.invalidate()
        timer = nil
        awayTimer?.invalidate()
        awayTimer = nil
        guard operation != [] else { return }
        Self.activateApp(at: screenPoint)
    }

    /// A drop doesn't activate the target app, so the mirror window would stay key. Hand focus to
    /// whatever app is under the drop point, which also lets a docked mirror window tuck away.
    private static func activateApp(at screenPoint: NSPoint) {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let point = CGPoint(x: screenPoint.x, y: primaryHeight - screenPoint.y)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return }
        let ownPID = ProcessInfo.processInfo.processIdentifier

        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let boundsDict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point) else { continue }
            NSRunningApplication(processIdentifier: pid)?.activate()
            return
        }
    }

    private static func tile(image: NSImage, size: CGFloat, angle: CGFloat?) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            let radius = max(10, size * 0.14)
            let clip = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()

            NSColor.white.withAlphaComponent(0.7).setStroke()
            clip.lineWidth = 2
            clip.stroke()

            if let angle {
                let badge = NSRect(x: rect.maxX - 30, y: rect.minY + 6, width: 24, height: 24)
                NSColor.black.withAlphaComponent(0.55).setFill()
                NSBezierPath(ovalIn: badge).fill()
                let arc = NSBezierPath()
                let degrees = angle * 180 / .pi
                arc.appendArc(withCenter: NSPoint(x: badge.midX, y: badge.midY), radius: 7, startAngle: degrees, endAngle: degrees + 270, clockwise: false)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                NSColor.white.setStroke()
                arc.stroke()
            }
            return true
        }
    }

    private static func spinnerImage(angle: CGFloat, size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()

            let arc = NSBezierPath()
            let degrees = angle * 180 / .pi
            arc.appendArc(withCenter: NSPoint(x: rect.midX, y: rect.midY), radius: 14, startAngle: degrees, endAngle: degrees + 270, clockwise: false)
            arc.lineWidth = 3
            arc.lineCapStyle = .round
            NSColor.white.setStroke()
            arc.stroke()
            return true
        }
    }

    private static func failureImage(size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()
            let symbol = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 26, weight: .semibold))
            let symbolSize = symbol?.size ?? .zero
            let target = NSRect(x: rect.midX - symbolSize.width / 2, y: rect.midY - symbolSize.height / 2, width: symbolSize.width, height: symbolSize.height)
            symbol?.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    private static func preview(for url: URL, maxEdge: CGFloat) -> NSImage {
        guard let image = NSImage(contentsOf: url) else {
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 64, height: 64)
            return icon
        }
        let scale = min(maxEdge / max(image.size.width, 1), maxEdge / max(image.size.height, 1), 1)
        let size = NSSize(width: max(image.size.width * scale, 1), height: max(image.size.height * scale, 1))
        return NSImage(size: size, flipped: false) { rect in
            let clip = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
            clip.addClip()
            image.draw(in: rect)
            NSColor.white.withAlphaComponent(0.6).setStroke()
            clip.lineWidth = 2
            clip.stroke()
            return true
        }
    }
}
