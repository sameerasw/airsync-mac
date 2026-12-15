//
//  ScreenshotDragButton.swift
//  AirSync
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ScreenshotDragButton: View {
    var body: some View {
        Image(systemName: "camera.viewfinder")
            .font(.system(size: 14, weight: .semibold))
            .foregroundColor(.primary.opacity(0.7))
            .frame(width: 28, height: 28)
            .overlay { ScreenshotDragSource() }
            .help(L("mirror.screenshot"))
    }
}

private struct ScreenshotDragSource: NSViewRepresentable {
    func makeNSView(context: Context) -> SourceView { SourceView() }
    func updateNSView(_ nsView: SourceView, context: Context) {}

    final class SourceView: NSView, NSDraggingSource {
        private var downPoint: NSPoint?
        private var didDrag = false
        private var capture: ScreenshotCapture?
        private var spinnerTimer: Timer?
        private var spinnerAngle: CGFloat = 0
        private var imageSize = NSSize(width: 64, height: 64)

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            downPoint = event.locationInWindow
            didDrag = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didDrag, let start = downPoint else { return }
            let point = event.locationInWindow
            guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
            didDrag = true
            beginDrag(with: event)
        }

        override func mouseUp(with event: NSEvent) {
            defer { downPoint = nil }
            guard !didDrag else { return }
            SummonManager.shared.summonScreenshot()
        }

        private func beginDrag(with event: NSEvent) {
            guard AppState.shared.adbConnected else {
                SummonManager.shared.summonScreenshot()
                return
            }
            let capture = ScreenshotCapture()
            self.capture = capture

            let item = NSDraggingItem(pasteboardWriter: capture)
            let origin = convert(event.locationInWindow, from: nil)
            item.setDraggingFrame(
                NSRect(x: origin.x - imageSize.width / 2, y: origin.y - imageSize.height / 2, width: imageSize.width, height: imageSize.height),
                contents: Self.spinnerImage(angle: 0, size: imageSize)
            )

            let session = beginDraggingSession(with: [item], event: event, source: self)
            session.animatesToStartingPositionsOnCancelOrFail = false

            spinnerAngle = 0
            let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self, weak session] _ in
                MainActor.assumeIsolated {
                    guard let self, let session else { return }
                    self.spinnerAngle += 0.45
                    self.update(session) { _, size in Self.spinnerImage(angle: self.spinnerAngle, size: size) }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            spinnerTimer = timer

            capture.start { [weak self, weak session] url in
                guard let self, let session else { return }
                self.spinnerTimer?.invalidate()
                self.spinnerTimer = nil
                let preview = url.flatMap { NSImage(contentsOf: $0) }
                self.update(session) { _, size in
                    guard let preview else { return Self.failureImage(size: size) }
                    return Self.thumbnail(of: preview, maxEdge: 140)
                }
            }
        }

        private func update(_ session: NSDraggingSession, image: @escaping (NSDraggingItem, NSSize) -> NSImage) {
            session.enumerateDraggingItems(options: [], for: nil, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
                let current = item.draggingFrame
                let next = image(item, current.size)
                let size = next.size
                let frame = NSRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2, width: size.width, height: size.height)
                item.setDraggingFrame(frame, contents: next)
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            spinnerTimer?.invalidate()
            spinnerTimer = nil
        }

        private static func spinnerImage(angle: CGFloat, size: NSSize) -> NSImage {
            NSImage(size: size, flipped: false) { rect in
                NSColor.black.withAlphaComponent(0.55).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()

                let center = NSPoint(x: rect.midX, y: rect.midY)
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: 14, startAngle: angle * 180 / .pi, endAngle: angle * 180 / .pi + 270, clockwise: false)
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
                symbol?.isTemplate = true
                let symbolSize = symbol?.size ?? .zero
                let target = NSRect(x: rect.midX - symbolSize.width / 2, y: rect.midY - symbolSize.height / 2, width: symbolSize.width, height: symbolSize.height)
                NSColor.white.set()
                symbol?.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
        }

        private static func thumbnail(of image: NSImage, maxEdge: CGFloat) -> NSImage {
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
}

private final class ScreenshotCapture: NSObject, NSPasteboardWriting, @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchGroup()
    private var fileURL: URL?
    private var data: Data?

    override init() {
        super.init()
        ready.enter()
    }

    func start(onFinish: @escaping @MainActor (URL?) -> Void) {
        ADBConnector.summonScreenshot { [weak self] data in
            guard let self else { return }
            let url = data.flatMap { self.store($0) }
            self.lock.withLock {
                self.data = data
                self.fileURL = url
            }
            self.ready.leave()
            DispatchQueue.main.async { onFinish(url) }
        }
    }

    private func store(_ data: Data) -> URL? {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("AirSyncScreenshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = directory.appendingPathComponent("Screenshot \(formatter.string(from: Date())).png")
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }

    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [.fileURL, .png]
    }

    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        .promised
    }

    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        guard ready.wait(timeout: .now() + 30) == .success else { return nil }
        let (url, data) = lock.withLock { (fileURL, data) }
        switch type {
        case .fileURL: return (url as NSURL?)?.pasteboardPropertyList(forType: .fileURL)
        case .png: return data
        default: return nil
        }
    }
}
