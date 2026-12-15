//
//  MirrorDockBurst.swift
//  AirSync
//

import SwiftUI
import AppKit

final class MirrorDockBurst {
    static let windowAppearsAfter: TimeInterval = 0.26
    private static let duration: TimeInterval = 0.75

    private var panel: NSPanel?
    private var pendingClose: DispatchWorkItem?

    func play(on screen: NSScreen, edge: MirrorDockController.Edge, at y: CGFloat, window frame: NSRect) {
        cancel()
        let local = CGRect(
            x: frame.minX - screen.frame.minX,
            y: screen.frame.maxY - frame.maxY,
            width: frame.width,
            height: frame.height
        )
        let origin = CGPoint(x: edge == .left ? 0 : screen.frame.width, y: screen.frame.maxY - y)
        let panel = LiveGlassPanel.overlay(MirrorDockBurstView(edge: edge, origin: origin, window: local))
        panel.setFrame(screen.frame, display: false)
        panel.orderFrontRegardless()
        self.panel = panel

        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.cancel() }
        }
        pendingClose = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration, execute: work)
    }

    func cancel() {
        pendingClose?.cancel()
        panel?.orderOut(nil)
        panel = nil
    }
}

struct MirrorDockBurstView: View {
    let edge: MirrorDockController.Edge
    let origin: CGPoint
    let window: CGRect

    private enum Stage { case bubble, swollen, window }

    @State private var stage = Stage.bubble
    @State private var opacity = 1.0

    private var frame: CGRect {
        let size: CGSize
        switch stage {
        case .window: return window
        case .bubble: size = CGSize(width: 104, height: 140)
        case .swollen: size = CGSize(width: 150, height: 170)
        }
        return CGRect(x: origin.x - size.width / 2, y: origin.y - size.height / 2, width: size.width, height: size.height)
    }

    var body: some View {
        let frame = frame
        let radius = stage == .window ? 24 : min(frame.width, frame.height) / 2
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        container {
            glass(shape)
                .overlay {
                    shape
                        .fill(LinearGradient(
                            colors: [.black.opacity(0.85), .clear],
                            startPoint: edge == .left ? .leading : .trailing,
                            endPoint: edge == .left ? .trailing : .leading
                        ))
                        .opacity(stage == .window ? 0 : 1)
                }
                .frame(width: frame.width, height: frame.height)
                .position(x: frame.midX, y: frame.midY)
        }
        .opacity(opacity)
        .ignoresSafeArea()
        .onAppear { open() }
    }

    private func open() {
        withAnimation(.easeOut(duration: 0.1)) { stage = .swollen }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.72).delay(0.08)) { stage = .window }
        withAnimation(.easeIn(duration: 0.28).delay(0.42)) { opacity = 0 }
    }

    @ViewBuilder
    private func container<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(content: content)
        } else {
            content()
        }
    }

    @ViewBuilder
    private func glass<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26.0, *) {
            Color.clear.glassEffect(.clear, in: shape)
        } else {
            shape.fill(.ultraThinMaterial)
        }
    }
}
