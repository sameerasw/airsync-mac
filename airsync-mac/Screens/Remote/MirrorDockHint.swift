//
//  MirrorDockHint.swift
//  AirSync
//

import SwiftUI
import AppKit
import Combine

final class LiveGlassPanel: NSPanel {
    @objc(_hasActiveAppearance) func hasActiveAppearance() -> Bool { true }

    static func overlay<Content: View>(_ content: Content) -> LiveGlassPanel {
        let panel = LiveGlassPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: content)
        return panel
    }
}

final class MirrorDockHint {
    private final class Model: ObservableObject {
        @Published var edge = MirrorDockController.Edge.right
        @Published var center: CGFloat = 0
        @Published var progress: CGFloat = 0
    }

    private struct HostedView: View {
        @ObservedObject var model: Model

        var body: some View {
            MirrorDockHintView(edge: model.edge, center: model.center, progress: model.progress)
                .animation(.spring(response: 0.32, dampingFraction: 0.62), value: model.progress)
                .animation(.spring(response: 0.22, dampingFraction: 0.78), value: model.center)
        }
    }

    private static let width: CGFloat = 96

    private let model = Model()
    private var panel: NSPanel?
    private var pendingClose: DispatchWorkItem?

    private(set) var isShowing = false
    var progress: CGFloat { model.progress }

    func show(on screen: NSScreen, edge: MirrorDockController.Edge, at y: CGFloat, progress: CGFloat) {
        pendingClose?.cancel()
        let frame = NSRect(
            x: edge == .left ? screen.frame.minX : screen.frame.maxX - Self.width,
            y: screen.frame.minY,
            width: Self.width,
            height: screen.frame.height
        )
        let panel = panel ?? LiveGlassPanel.overlay(HostedView(model: model))
        self.panel = panel
        if panel.frame != frame { panel.setFrame(frame, display: false) }

        let center = screen.frame.maxY - y
        if !isShowing {
            isShowing = true
            model.edge = edge
            model.center = center
            panel.orderFrontRegardless()
        }
        model.edge = edge
        model.center = center
        model.progress = min(1, max(0, progress))
    }

    func hide() {
        guard isShowing else { return }
        isShowing = false
        model.progress = 0
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.panel?.orderOut(nil) }
        }
        pendingClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func dismiss() {
        pendingClose?.cancel()
        isShowing = false
        model.progress = 0
        panel?.orderOut(nil)
    }
}

struct MirrorDockHintView: View {
    let edge: MirrorDockController.Edge
    let center: CGFloat
    let progress: CGFloat

    var body: some View {
        GeometryReader { geometry in
            let bulge = LiquidBulge(edge: edge, center: center, depth: progress * 52, spread: 150 + progress * 50)
            let reach = max(1, progress * 52) / max(1, geometry.size.width)

            ZStack {
                glass(in: bulge)

                bulge.fill(
                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.85), location: 0),
                            .init(color: .black.opacity(0.4), location: 0.45),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: UnitPoint(x: edge == .left ? 0 : 1, y: 0.5),
                        endPoint: UnitPoint(x: edge == .left ? reach : 1 - reach, y: 0.5)
                    )
                )

                Image(systemName: "iphone")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(Double(progress) * 0.9))
                    .position(x: edge == .left ? progress * 22 : geometry.size.width - progress * 22, y: center)
            }
            .opacity(progress > 0.01 ? 1 : 0)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func glass(in shape: LiquidBulge) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer {
                Color.clear.glassEffect(.clear, in: shape)
            }
        } else {
            shape.fill(.ultraThinMaterial)
        }
    }
}

struct LiquidBulge: Shape {
    let edge: MirrorDockController.Edge
    var center: CGFloat
    var depth: CGFloat
    var spread: CGFloat

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { AnimatablePair(center, AnimatablePair(depth, spread)) }
        set {
            center = newValue.first
            depth = newValue.second.first
            spread = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let base = edge == .left ? rect.minX : rect.maxX
        let tip = base + (edge == .left ? 1 : -1) * max(0, depth)
        let top = center - spread / 2
        let bottom = center + spread / 2

        var path = Path()
        path.move(to: CGPoint(x: base, y: top))
        path.addCurve(
            to: CGPoint(x: tip, y: center),
            control1: CGPoint(x: base, y: top + spread * 0.26),
            control2: CGPoint(x: tip, y: center - spread * 0.24)
        )
        path.addCurve(
            to: CGPoint(x: base, y: bottom),
            control1: CGPoint(x: tip, y: center + spread * 0.24),
            control2: CGPoint(x: base, y: bottom - spread * 0.26)
        )
        path.closeSubpath()
        return path
    }
}
