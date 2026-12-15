//
//  ScreenshotDragButton.swift
//  AirSync
//

import SwiftUI
import AppKit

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

    final class SourceView: NSView {
        private var downPoint: NSPoint?
        private var didDrag = false
        private let dragger = LazyFileDragger()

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
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let destination = DragTempFiles.directory().appendingPathComponent("Screenshot \(formatter.string(from: Date())).png")
            dragger.begin(in: self, event: event, offersImageData: true, expectedURL: destination) { done in
                ADBConnector.summonScreenshot { data in
                    done(data.flatMap { (try? $0.write(to: destination)) != nil ? destination : nil })
                }
            }
        }
    }
}

enum DragTempFiles {
    static func directory() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AirSyncDrags", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
