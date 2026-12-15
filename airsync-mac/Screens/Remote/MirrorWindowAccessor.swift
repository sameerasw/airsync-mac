//
//  MirrorWindowAccessor.swift
//  airsync-mac
//

import SwiftUI
import AppKit

struct MirrorWindowAccessor: NSViewRepresentable {
    let hideOnAttach: Bool
    let isDocked: () -> Bool
    let callback: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = AccessorView()
        view.hideOnAttach = hideOnAttach
        view.isDocked = isDocked
        view.callback = callback
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? AccessorView else { return }
        view.hideOnAttach = hideOnAttach
        view.isDocked = isDocked
        view.callback = callback
    }

    final class AccessorView: NSView {
        var hideOnAttach = false
        var isDocked: () -> Bool = { false }
        var callback: (NSWindow) -> Void = { _ in }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if hideOnAttach, let newWindow { newWindow.alphaValue = 0 }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let hidden = hideOnAttach
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.callback(window)
            }
            if hidden {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak window] in
                    guard let self, let window, window.alphaValue == 0, !self.isDocked() else { return }
                    window.alphaValue = 1
                }
            }
        }
    }
}
