//
//  MediaDragCoordinator.swift
//  AirSync
//

import AppKit

/// Bridges a long-press on the phone's recent media grid to a native macOS drag once the
/// pointer leaves the mirror window.
@MainActor
final class MediaDragCoordinator {
    static let shared = MediaDragCoordinator()

    private struct Candidate {
        let path: String
        let name: String
        let thumbnail: NSImage?
        let sizeFraction: CGFloat
        let announcedAt: TimeInterval
    }

    private let maxAge: TimeInterval = 30
    private var candidate: Candidate?
    private let dragger = LazyFileDragger()

    func announce(path: String, name: String, thumbnail: NSImage?, sizeFraction: CGFloat) {
        candidate = Candidate(path: path, name: name, thumbnail: thumbnail, sizeFraction: sizeFraction, announcedAt: ProcessInfo.processInfo.systemUptime)
    }

    func clear() {
        candidate = nil
    }

    func beginDrag(from view: NSView, event: NSEvent) -> Bool {
        guard let candidate, ProcessInfo.processInfo.systemUptime - candidate.announcedAt < maxAge else { return false }
        self.candidate = nil
        let lead = candidate.thumbnail.map {
            LazyFileDragger.Lead(image: $0, startSize: max(48, view.bounds.width * candidate.sizeFraction))
        }
        let destination = DragTempFiles.directory().appendingPathComponent((candidate.path as NSString).lastPathComponent)
        dragger.begin(in: view, event: event, offersImageData: false, expectedURL: destination, lead: lead) { done in
            Task.detached {
                done(await ScrcpyServerManager.shared.pullFile(candidate.path, to: destination))
            }
        }
        return true
    }
}
