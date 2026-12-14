//
//  MirrorDockController.swift
//  AirSync
//

import SwiftUI
import AppKit
import Combine

final class MirrorDockController: ObservableObject {
    enum Edge { case left, right }

    @Published private(set) var dockedEdge: Edge?
    private(set) var isDragging = false

    private let sliverWidth: CGFloat = 28
    private let peekWidth: CGFloat = 76
    private let restoreMargin: CGFloat = 16
    private let dockOvershootRatio: CGFloat = 0.25
    private let throwSpeed: CGFloat = 900
    private let velocityWindow: TimeInterval = 0.1

    private weak var window: NSWindow?
    private var homeEdge: Edge?
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var samples: [(time: TimeInterval, location: NSPoint)] = []
    private var pendingRedock: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var levelBeforeDock: NSWindow.Level = .normal
    private var isPeeking = false
    private var animationCount = 0

    func attach(to window: NSWindow) {
        self.window = window
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
    }

    func dragBegan(at location: NSPoint, time: TimeInterval) {
        guard let window, dockedEdge == nil else { return }
        isDragging = true
        dragStart = (location, window.frame.origin)
        samples = [(time, location)]
    }

    func dragMoved(to location: NSPoint, time: TimeInterval) {
        guard let window, let start = dragStart else { return }
        let dx = location.x - start.mouse.x
        let dy = location.y - start.mouse.y
        if abs(dx) > 3 || abs(dy) > 3 { homeEdge = nil }

        var origin = NSPoint(x: start.origin.x + dx, y: start.origin.y + dy)
        if let visible = screen(for: window)?.visibleFrame {
            origin.y = min(origin.y, visible.maxY - window.frame.height)
        }
        window.setFrameOrigin(origin)

        samples.append((time, location))
        samples.removeAll { time - $0.time > velocityWindow * 2 }
    }

    func dragEnded(at location: NSPoint, time: TimeInterval) {
        guard let window, let start = dragStart else { return }
        isDragging = false
        dragStart = nil
        let velocity = releaseVelocity(at: location, time: time)
        samples = []

        guard abs(location.x - start.mouse.x) > 3, let visible = screen(for: window)?.visibleFrame else { return }
        let frame = window.frame

        if abs(velocity.dx) > throwSpeed && abs(velocity.dx) > abs(velocity.dy) {
            dock(velocity.dx > 0 ? .right : .left)
        } else if frame.maxX - visible.maxX > frame.width * dockOvershootRatio {
            dock(.right)
        } else if visible.minX - frame.minX > frame.width * dockOvershootRatio {
            dock(.left)
        }
    }

    func reposition() {
        guard let dockedEdge, animationCount == 0 else { return }
        move(to: dockedFrame(for: dockedEdge), animated: false)
    }

    func setPeeking(_ peeking: Bool) {
        guard let dockedEdge else { return }
        isPeeking = peeking
        move(to: dockedFrame(for: dockedEdge), animated: true)
    }

    func reveal(animated: Bool = true) {
        guard let window, let edge = dockedEdge, let visible = screen(for: window)?.visibleFrame else { return }
        dockedEdge = nil
        isPeeking = false
        window.level = levelBeforeDock

        var frame = window.frame
        frame.origin.x = edge == .left ? visible.minX + restoreMargin : visible.maxX - frame.width - restoreMargin
        move(to: frame, animated: animated)
    }

    func windowResignedKey() {
        pendingRedock?.cancel()
        guard homeEdge != nil, dockedEdge == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, let edge = self.homeEdge,
                      self.dockedEdge == nil, !self.isDragging, !window.isKeyWindow, window.attachedSheet == nil else { return }
                self.dock(edge)
            }
        }
        pendingRedock = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func reset() {
        pendingRedock?.cancel()
        reveal(animated: false)
        homeEdge = nil
        isDragging = false
        dragStart = nil
    }

    private func releaseVelocity(at location: NSPoint, time: TimeInterval) -> CGVector {
        guard let first = samples.first(where: { time - $0.time <= velocityWindow }) ?? samples.last,
              time - first.time > 0.008 else { return .zero }
        let elapsed = CGFloat(max(time - first.time, 0.03))
        return CGVector(dx: (location.x - first.location.x) / elapsed, dy: (location.y - first.location.y) / elapsed)
    }

    private func dock(_ edge: Edge) {
        guard let window, let screen = screen(for: window), !hasNeighbour(of: screen, on: edge) else { return }
        levelBeforeDock = window.level
        window.level = .floating
        window.makeFirstResponder(nil)
        homeEdge = edge
        dockedEdge = edge
        isPeeking = false
        move(to: dockedFrame(for: edge), animated: true)
    }

    private func dockedFrame(for edge: Edge) -> NSRect {
        guard let window, let visible = screen(for: window)?.visibleFrame else { return .zero }
        let shown = isPeeking ? peekWidth : sliverWidth
        var frame = window.frame
        frame.origin.x = edge == .left ? visible.minX - frame.width + shown : visible.maxX - shown
        frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        return frame
    }

    private func move(to frame: NSRect, animated: Bool) {
        guard let window, frame != .zero else { return }
        guard animated else {
            window.setFrame(frame, display: true)
            return
        }
        animationCount += 1
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.05)
            window.animator().setFrame(frame, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.animationCount -= 1 }
        })
    }

    private func screen(for window: NSWindow) -> NSScreen? {
        func overlap(_ screen: NSScreen) -> CGFloat {
            let shared = screen.frame.intersection(window.frame)
            return shared.width * shared.height
        }
        return NSScreen.screens.max { overlap($0) < overlap($1) }
    }

    private func hasNeighbour(of screen: NSScreen, on edge: Edge) -> Bool {
        NSScreen.screens.contains { other in
            guard other != screen, other.frame.minY < screen.frame.maxY, other.frame.maxY > screen.frame.minY else { return false }
            return edge == .left ? other.frame.maxX <= screen.frame.minX + 1 : other.frame.minX >= screen.frame.maxX - 1
        }
    }
}

struct MirrorDockHandle: View {
    let edge: MirrorDockController.Edge
    let dock: MirrorDockController

    var body: some View {
        ZStack(alignment: edge == .left ? .trailing : .leading) {
            DockBlur()
                .allowsHitTesting(false)

            DockHandleArea(dock: dock)

            Image(systemName: edge == .left ? "chevron.compact.right" : "chevron.compact.left")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28)
                .frame(maxHeight: .infinity)
                .background(.black.opacity(0.45))
                .allowsHitTesting(false)
        }
    }
}

private struct DockHandleArea: NSViewRepresentable {
    let dock: MirrorDockController

    func makeNSView(context: Context) -> DockHandleView {
        let view = DockHandleView()
        view.dock = dock
        return view
    }

    func updateNSView(_ nsView: DockHandleView, context: Context) {}

    final class DockHandleView: NSView {
        weak var dock: MirrorDockController?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach { removeTrackingArea($0) }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { dock?.setPeeking(true) }
        override func mouseExited(with event: NSEvent) { dock?.setPeeking(false) }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {}

        override func mouseUp(with event: NSEvent) {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            dock?.reveal()
        }
    }
}

private struct DockBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .fullScreenUI
        view.blendingMode = .withinWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

struct MirrorDragArea: NSViewRepresentable {
    let dock: MirrorDockController

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.dock = dock
        return view
    }

    func updateNSView(_ nsView: DragView, context: Context) {}

    final class DragView: NSView {
        weak var dock: MirrorDockController?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { dock?.dragBegan(at: NSEvent.mouseLocation, time: event.timestamp) }
        override func mouseDragged(with event: NSEvent) { dock?.dragMoved(to: NSEvent.mouseLocation, time: event.timestamp) }
        override func mouseUp(with event: NSEvent) { dock?.dragEnded(at: NSEvent.mouseLocation, time: event.timestamp) }
    }
}
