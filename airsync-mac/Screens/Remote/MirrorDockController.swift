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
    var onSettled: (() -> Void)?
    var onHandleClick: (() -> Void)?
    var isMoving: Bool { animationCount > 0 }

    static let hoverInteractionsKey = "mirrorDockHoverInteractions"
    static let sensitivityKey = "mirrorDockSensitivity"

    static let hoverHintKey = "mirrorDockHoverHint"
    static let alwaysOnTopKey = "mirrorAlwaysOnTop"
    static let allSpacesKey = "mirrorShowOnAllSpaces"
    static let pressureKey = "mirrorDockPressure"
    static let startDockedKey = "mirrorStartDocked"
    static let lastEdgeKey = "mirrorDockLastEdge"
    static let lastYKey = "mirrorDockLastY"
    static let pressureRange: ClosedRange<Double> = 100...600
    static let defaultPressure: Double = 240

    enum Sensitivity: String, CaseIterable { case edge, pressure }

    private enum Peek { case hidden, near, hovered }

    private let sliverWidth: CGFloat = 24
    private let peekWidth: CGFloat = 76
    private let nearDistance: CGFloat = 110
    private let leaveMargin: CGFloat = 90
    private let leaveDelay: TimeInterval = 0.4
    private let restoreMargin: CGFloat = 16
    private let dockOvershootRatio: CGFloat = 0.25
    private let throwSpeed: CGFloat = 2600
    private let throwDistance: CGFloat = 120
    private let velocityWindow: TimeInterval = 0.1

    private weak var window: NSWindow?
    private var originalBehavior: NSWindow.CollectionBehavior = []
    private var homeEdge: Edge?
    private var dragStart: (mouse: NSPoint, origin: NSPoint)?
    private var samples: [(time: TimeInterval, location: NSPoint)] = []
    private var pendingRedock: DispatchWorkItem?
    private var screenObserver: NSObjectProtocol?
    private var peek = Peek.hidden
    private var animationCount = 0
    private var dockScreen: NSScreen?
    private var pointerTimer: Timer?
    private var isArmed = false
    private var isHoverRevealed = false
    private var leftAreaAt: TimeInterval?
    private var pushMonitors: [Any] = []
    private var pressure: CGFloat = 0
    private var lastPushTime: TimeInterval = 0
    private var previousApp: NSRunningApplication?
    private weak var previousKeyWindow: NSWindow?

    private let hint = MirrorDockHint()
    private let burst = MirrorDockBurst()
    private var pendingAppearance: DispatchWorkItem?
    private let edgeDistance: CGFloat = 2
    private let edgeArmDistance: CGFloat = 40
    private let dragRevealDistance: CGFloat = 28
    private var dragPasteboardCount = NSPasteboard(name: .drag).changeCount
    private var requiredPressure: CGFloat {
        let stored = UserDefaults.standard.object(forKey: Self.pressureKey) as? Double ?? Self.defaultPressure
        return min(Self.pressureRange.upperBound, max(Self.pressureRange.lowerBound, stored))
    }
    private let maxPushPerEvent: CGFloat = 20
    private let settleDelay: TimeInterval = 0.25
    private var reachedEdgeAt: TimeInterval?

    private var hoverInteractions: Bool {
        UserDefaults.standard.bool(forKey: Self.hoverInteractionsKey)
    }

    private var sensitivity: Sensitivity {
        UserDefaults.standard.string(forKey: Self.sensitivityKey).flatMap(Sensitivity.init) ?? .edge
    }

    static weak var current: MirrorDockController?

    func attach(to window: NSWindow) {
        Self.current = self
        if self.window !== window { originalBehavior = window.collectionBehavior }
        self.window = window
        updatePlacement()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
    }

    func updatePlacement() {
        guard let window else { return }
        let isOnTop = UserDefaults.standard.bool(forKey: Self.alwaysOnTopKey) || dockedEdge != nil || isHoverRevealed
        window.level = isOnTop ? .floating : .normal

        var behavior = originalBehavior
        if UserDefaults.standard.bool(forKey: Self.allSpacesKey) || homeEdge != nil {
            behavior.subtract([.moveToActiveSpace, .fullScreenPrimary, .fullScreenNone])
            behavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
        window.collectionBehavior = behavior
        window.childWindows?.forEach { $0.collectionBehavior = behavior }
    }

    func dockInitially() {
        guard let window else { return }
        if dockedEdge != nil {
            reset()
            dockedEdge = nil
        }
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: Self.lastEdgeKey).flatMap { $0 == "left" ? Edge.left : Edge.right } ?? .right
        if let y = defaults.object(forKey: Self.lastYKey) as? Double {
            var origin = NSPoint(x: window.frame.origin.x, y: y)
            if let visible = (screen(for: window) ?? NSScreen.main)?.visibleFrame {
                origin.y = min(max(origin.y, visible.minY), max(visible.minY, visible.maxY - window.frame.height))
            }
            window.setFrameOrigin(origin)
        }
        window.alphaValue = 0
        dock(saved, animated: false)
        if dockedEdge == nil { dock(saved == .left ? .right : .left, animated: false) }
        if dockedEdge == nil {
            window.alphaValue = 1
        } else {
            holdInitialDock()
        }
    }

    private func holdInitialDock() {
        for delay in [0.05, 0.15, 0.3, 0.6, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, let edge = self.dockedEdge,
                          self.animationCount == 0, !self.isDragging, !self.isHoverRevealed else { return }
                    let target = self.dockedFrame(for: edge)
                    guard target != .zero, window.frame != target else { return }
                    self.move(to: target, animated: false)
                }
            }
        }
    }

    func dragBegan(at location: NSPoint, time: TimeInterval) {
        guard let window, dockedEdge == nil else { return }
        isHoverRevealed = false
        updatePlacement()
        previousApp = nil
        previousKeyWindow = nil
        stopTracking()
        cancelBurst()
        window.alphaValue = 1
        isDragging = true
        dragStart = (location, window.frame.origin)
        samples = [(time, location)]
    }

    func dragMoved(to location: NSPoint, time: TimeInterval) {
        guard let window, let start = dragStart else { return }
        let dx = location.x - start.mouse.x
        let dy = location.y - start.mouse.y
        if homeEdge != nil && (abs(dx) > 3 || abs(dy) > 3) {
            homeEdge = nil
            updatePlacement()
        }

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

        let travel = location.x - start.mouse.x
        guard abs(travel) > 3, let visible = screen(for: window)?.visibleFrame else { return }
        let frame = window.frame
        let isThrow = abs(velocity.dx) > throwSpeed && abs(velocity.dx) > abs(velocity.dy) * 1.5
            && abs(travel) > throwDistance && (travel > 0) == (velocity.dx > 0)

        if isThrow {
            dock(velocity.dx > 0 ? .right : .left)
        } else if frame.maxX - visible.maxX > frame.width * dockOvershootRatio {
            dock(.right)
        } else if visible.minX - frame.minX > frame.width * dockOvershootRatio {
            dock(.left)
        }
    }

    func reposition() {
        guard let dockedEdge, animationCount == 0 else { return }
        if let dockScreen, !NSScreen.screens.contains(dockScreen) { self.dockScreen = NSScreen.screens.first }
        move(to: dockedFrame(for: dockedEdge), animated: false)
    }

    func reveal(animated: Bool = true, byHover: Bool = false, forDrag: Bool = false) {
        guard let window, let edge = dockedEdge, let visible = dockScreen?.visibleFrame else { return }
        let forDrag = forDrag || isContentDragActive
        cancelBurst()
        dockedEdge = nil
        peek = .hidden
        leftAreaAt = nil
        isHoverRevealed = byHover
        if !byHover { stopTracking() }
        updatePlacement()
        window.hasShadow = true

        var frame = window.frame
        frame.origin.x = edge == .left ? visible.minX + restoreMargin : visible.maxX - frame.width - restoreMargin
        if byHover, animated, !forDrag, UserDefaults.standard.bool(forKey: Self.hoverHintKey), let screen = dockScreen {
            hint.dismiss()
            burstOpen(window, to: frame, from: edge, on: screen)
        } else {
            hint.hide()
            move(to: frame, animated: animated)
        }
        if byHover && !forDrag { takeFocus() }
    }

    private func burstOpen(_ window: NSWindow, to frame: NSRect, from edge: Edge, on screen: NSScreen) {
        window.alphaValue = 0
        window.ignoresMouseEvents = false
        window.setFrame(frame, display: true)

        let pointer = NSEvent.mouseLocation.y
        burst.play(on: screen, edge: edge, at: min(max(pointer, frame.minY + 80), frame.maxY - 80), window: frame)

        animationCount += 1
        let work = DispatchWorkItem { [weak self, weak window] in
            MainActor.assumeIsolated {
                self?.pendingAppearance = nil
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.22
                    window?.animator().alphaValue = 1
                }, completionHandler: {
                    MainActor.assumeIsolated { self?.finishAnimation() }
                })
            }
        }
        pendingAppearance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + MirrorDockBurst.windowAppearsAfter, execute: work)
    }

    private func cancelBurst() {
        burst.cancel()
        guard let pendingAppearance else { return }
        pendingAppearance.cancel()
        self.pendingAppearance = nil
        finishAnimation()
    }

    private func finishAnimation() {
        animationCount -= 1
        if animationCount == 0 { onSettled?() }
    }

    func pointerPushed(by deltaX: CGFloat, at mouse: NSPoint, time: TimeInterval) {
        guard let edge = dockedEdge, hoverInteractions, sensitivity == .pressure, isArmed,
              let window, let screen = dockScreen else { return }
        let isLevel = mouse.y >= window.frame.minY - 40 && mouse.y <= window.frame.maxY + 40
        guard isLevel, distance(from: mouse, to: edge, of: screen.frame) <= edgeDistance else {
            pressure = 0
            reachedEdgeAt = nil
            return
        }
        guard let reachedEdgeAt else {
            reachedEdgeAt = time
            return
        }
        guard time - reachedEdgeAt >= settleDelay else { return }
        if time - lastPushTime > 0.25 { pressure = 0 }
        lastPushTime = time
        let push = min(maxPushPerEvent, max(0, edge == .left ? -deltaX : deltaX))
        pressure += push
        if pressure >= requiredPressure {
            MirrorHaptics.shared.tick()
            reveal(byHover: true)
        } else {
            if push > 0 { MirrorHaptics.shared.rumble(intensity: pressure / requiredPressure, time: time) }
            showHint(edge, on: screen, at: mouse.y, progress: 0.35 + 0.65 * pressure / requiredPressure)
        }
    }

    private func showHint(_ edge: Edge, on screen: NSScreen, at y: CGFloat, progress: CGFloat) {
        guard UserDefaults.standard.bool(forKey: Self.hoverHintKey) else {
            hint.hide()
            return
        }
        hint.show(on: screen, edge: edge, at: y, progress: progress)
    }

    private func takeFocus() {
        guard let window else { return }
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == .current ? nil : front
        previousKeyWindow = front == .current ? NSApp.keyWindow : nil
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func giveBackFocus() {
        defer {
            previousApp = nil
            previousKeyWindow = nil
        }
        guard NSApp.isActive, window?.isKeyWindow == true else { return }
        if let previousApp, !previousApp.isTerminated {
            NSApp.yieldActivation(to: previousApp)
            previousApp.activate()
        } else if let previousKeyWindow, previousKeyWindow !== window, previousKeyWindow.isVisible {
            previousKeyWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func distance(from mouse: NSPoint, to edge: Edge, of frame: NSRect) -> CGFloat {
        max(0, edge == .left ? mouse.x - frame.minX : frame.maxX - mouse.x)
    }

    func pointerMoved(to mouse: NSPoint, time: TimeInterval, isPressed: Bool) {
        if !isPressed { dragPasteboardCount = NSPasteboard(name: .drag).changeCount }
        if let edge = dockedEdge {
            trackDocked(edge, mouse: mouse, time: time, isPressed: isPressed)
        } else if isHoverRevealed {
            trackRevealed(mouse: mouse, time: time, isPressed: isPressed)
        }
    }

    private var isContentDragActive: Bool {
        NSEvent.pressedMouseButtons != 0 && NSPasteboard(name: .drag).changeCount != dragPasteboardCount
    }

    private func trackDocked(_ edge: Edge, mouse: NSPoint, time: TimeInterval, isPressed: Bool) {
        guard let window, let screen = dockScreen else { return }
        let isLevel = mouse.y >= window.frame.minY - 40 && mouse.y <= window.frame.maxY + 40

        if isContentDragActive {
            hint.hide()
            if isLevel, distance(from: mouse, to: edge, of: screen.frame) <= dragRevealDistance {
                reveal(byHover: true, forDrag: true)
            }
            return
        }

        if hoverInteractions {
            trackEdge(edge, on: screen, mouse: mouse, time: time, isLevel: isLevel, isPressed: isPressed)
            return
        }
        hint.hide()

        let distance = distance(from: mouse, to: edge, of: screen.visibleFrame)
        let isNear = isLevel && distance <= nearDistance

        if !isArmed {
            if !isNear { isArmed = true }
            return
        }
        guard !isPressed else { return }

        let next: Peek
        if !isNear {
            next = .hidden
        } else if (peek == .near && distance <= sliverWidth) || (peek == .hovered && distance <= peekWidth + 8) {
            next = .hovered
        } else {
            next = .near
        }

        guard next != peek else { return }
        peek = next
        window.hasShadow = next != .hidden
        move(to: dockedFrame(for: edge), animated: true)
    }

    private func trackEdge(_ edge: Edge, on screen: NSScreen, mouse: NSPoint, time: TimeInterval, isLevel: Bool, isPressed: Bool) {
        if peek != .hidden {
            peek = .hidden
            move(to: dockedFrame(for: edge), animated: true)
        }

        let fromEdge = distance(from: mouse, to: edge, of: screen.frame)
        if !isArmed {
            if !(isLevel && fromEdge <= edgeArmDistance) { isArmed = true }
            hint.hide()
            return
        }
        guard isLevel, !isPressed else {
            hint.hide()
            return
        }

        switch sensitivity {
        case .edge:
            if fromEdge <= edgeDistance {
                MirrorHaptics.shared.tick()
                reveal(byHover: true)
            } else if fromEdge <= nearDistance {
                showHint(edge, on: screen, at: mouse.y, progress: 0.2 + 0.8 * (1 - fromEdge / nearDistance))
            } else {
                hint.hide()
            }
        case .pressure:
            if fromEdge > edgeDistance {
                pressure = 0
                reachedEdgeAt = nil
                hint.hide()
            } else {
                if reachedEdgeAt == nil { reachedEdgeAt = time }
                if time - lastPushTime > 0.25 { pressure = 0 }
                showHint(edge, on: screen, at: mouse.y, progress: 0.35 + 0.65 * pressure / requiredPressure)
            }
        }
    }

    private func trackRevealed(mouse: NSPoint, time: TimeInterval, isPressed: Bool) {
        guard let window, let edge = homeEdge, let screen = dockScreen, !isDragging else { return }
        var area = window.frame.insetBy(dx: -leaveMargin, dy: -leaveMargin)
        let edgeX = edge == .left ? screen.frame.minX - 1 : screen.frame.maxX + 1
        area = area.union(NSRect(x: edgeX, y: area.minY, width: 0.5, height: area.height))

        guard !area.contains(mouse), !isPressed else {
            leftAreaAt = nil
            return
        }
        let since = leftAreaAt ?? time
        leftAreaAt = since
        if time - since >= leaveDelay {
            dock(edge)
            giveBackFocus()
        }
    }

    private func startTracking() {
        guard pointerTimer == nil else { return }
        dragPasteboardCount = NSPasteboard(name: .drag).changeCount
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pointerMoved(to: NSEvent.mouseLocation, time: ProcessInfo.processInfo.systemUptime, isPressed: NSEvent.pressedMouseButtons != 0)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer

        let push: (NSEvent) -> Void = { [weak self] event in
            MainActor.assumeIsolated {
                self?.pointerPushed(by: event.deltaX, at: NSEvent.mouseLocation, time: event.timestamp)
            }
        }
        pushMonitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: push),
            NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
                push(event)
                return event
            }
        ].compactMap { $0 }
    }

    private func stopTracking() {
        hint.hide()
        pointerTimer?.invalidate()
        pointerTimer = nil
        pushMonitors.forEach { NSEvent.removeMonitor($0) }
        pushMonitors = []
    }

    func tuckAwayAfterDragOut() {
        guard let edge = homeEdge, dockedEdge == nil, !isDragging else { return }
        dock(edge)
        giveBackFocus()
        if NSApp.isActive { NSApp.deactivate() }
    }

    func windowResignedKey() {
        pendingRedock?.cancel()
        guard homeEdge != nil, dockedEdge == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, let edge = self.homeEdge,
                      self.dockedEdge == nil, !self.isDragging, !self.isHoverRevealed, !window.isKeyWindow, window.attachedSheet == nil else { return }
                self.dock(edge)
            }
        }
        pendingRedock = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func reset() {
        pendingRedock?.cancel()
        cancelBurst()
        window?.alphaValue = 1
        reveal(animated: false)
        stopTracking()
        isHoverRevealed = false
        homeEdge = nil
        updatePlacement()
        previousApp = nil
        previousKeyWindow = nil
        isDragging = false
        dragStart = nil
    }

    private func releaseVelocity(at location: NSPoint, time: TimeInterval) -> CGVector {
        guard let first = samples.first(where: { time - $0.time <= velocityWindow }) ?? samples.last,
              time - first.time > 0.008 else { return .zero }
        let elapsed = CGFloat(max(time - first.time, 0.03))
        return CGVector(dx: (location.x - first.location.x) / elapsed, dy: (location.y - first.location.y) / elapsed)
    }

    private func dock(_ edge: Edge, animated: Bool = true) {
        guard let window, let screen = isHoverRevealed ? dockScreen : screen(for: window), !hasNeighbour(of: screen, on: edge) else { return }
        cancelBurst()
        dockScreen = screen
        window.makeFirstResponder(nil)
        homeEdge = edge
        dockedEdge = edge
        UserDefaults.standard.set(edge == .left ? "left" : "right", forKey: Self.lastEdgeKey)
        UserDefaults.standard.set(Double(window.frame.origin.y), forKey: Self.lastYKey)
        peek = .hidden
        pressure = 0
        reachedEdgeAt = nil
        isArmed = false
        isHoverRevealed = false
        updatePlacement()
        leftAreaAt = nil
        window.hasShadow = false
        move(to: dockedFrame(for: edge), animated: animated)
        startTracking()
    }

    private func dockedFrame(for edge: Edge) -> NSRect {
        guard let window, let visible = dockScreen?.visibleFrame else { return .zero }
        let shown: CGFloat = switch peek {
        case .hidden: 1
        case .near: sliverWidth
        case .hovered: peekWidth
        }
        var frame = window.frame
        frame.origin.x = edge == .left ? visible.minX - frame.width + shown : visible.maxX - shown
        frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
        return frame
    }

    private func move(to frame: NSRect, animated: Bool) {
        guard let window, frame != .zero else { return }
        let isHidden = dockedEdge != nil && peek == .hidden
        window.ignoresMouseEvents = isHidden
        guard animated else {
            window.setFrame(frame, display: true)
            window.alphaValue = isHidden ? 0 : 1
            return
        }
        animationCount += 1
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.28
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.05)
            window.animator().setFrame(frame, display: true)
            window.animator().alphaValue = isHidden ? 0 : 1
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.finishAnimation() }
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

            Image(systemName: "iphone")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 24)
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

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {}

        override func mouseUp(with event: NSEvent) {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            dock?.reveal()
            dock?.onHandleClick?()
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
