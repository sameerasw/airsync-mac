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
        let destination: URL
        let pull: Task<URL?, Never>
    }

    private let maxAge: TimeInterval = 30
    private var candidate: Candidate?
    private let dragger = LazyFileDragger()

    /// The pull starts on long-press so the file is usually ready by the time the pointer leaves the window.
    func announce(path: String, name: String, thumbnail: NSImage?, sizeFraction: CGFloat) {
        discard(candidate)
        let destination = DragTempFiles.directory().appendingPathComponent((path as NSString).lastPathComponent)
        let pull = Task.detached {
            await ScrcpyServerManager.shared.pullFile(path, to: destination)
        }
        candidate = Candidate(
            path: path, name: name, thumbnail: thumbnail, sizeFraction: sizeFraction,
            announcedAt: ProcessInfo.processInfo.systemUptime, destination: destination, pull: pull
        )
    }

    func clear() {
        discard(candidate)
        candidate = nil
    }

    private func discard(_ candidate: Candidate?) {
        guard let candidate else { return }
        candidate.pull.cancel()
        let directory = candidate.destination.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
    }

    func beginDrag(from view: NSView, event: NSEvent) -> Bool {
        guard let candidate, ProcessInfo.processInfo.systemUptime - candidate.announcedAt < maxAge else { return false }
        self.candidate = nil
        let lead = candidate.thumbnail.map {
            LazyFileDragger.Lead(image: $0, startSize: max(48, view.bounds.width * candidate.sizeFraction))
        }
        dragger.begin(in: view, event: event, offersImageData: false, expectedURL: candidate.destination, lead: lead) { done in
            Task.detached {
                done(await candidate.pull.value)
            }
        }
        return true
    }
}
