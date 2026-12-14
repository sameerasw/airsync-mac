//
//  NavbarWindowController.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-06-03.
//

import AppKit
import SwiftUI

class NavbarWindowController {
    var window: NSWindow?
    private var isDismissing = false
    
    func show(parent: NSWindow, isMirroring: Bool) {
        guard !isDismissing else { return }
        
        if window == nil {
            let width: CGFloat = 140
            let height: CGFloat = 40
            
            let parentFrame = parent.frame
            let x = parentFrame.origin.x + (parentFrame.size.width - width) / 2
            // Start slightly higher (tucked right below parent frame)
            let endY = restingY(for: parent, height: height)
            let startY = endY > parentFrame.origin.y ? parentFrame.maxY - height / 2 : parentFrame.origin.y - height / 2
            
            let panel = NonFocusableWindow(
                contentRect: NSRect(x: x, y: startY, width: width, height: height),
                styleMask: [.borderless, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = parent.level
            panel.alphaValue = 0.0
            
            let hostingView = NSHostingView(rootView: FloatingNavbar())
            hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)
            panel.contentView = hostingView
            
            self.window = panel
            panel.collectionBehavior = parent.collectionBehavior
            parent.addChildWindow(panel, ordered: .above)
            
            // Slide down animation
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().setFrame(NSRect(x: x, y: endY, width: width, height: height), display: true)
                panel.animator().alphaValue = 1.0
            })
        } else {
            window?.level = parent.level
            updatePosition(parent: parent)
        }
    }
    
    private func restingY(for parent: NSWindow, height: CGFloat) -> CGFloat {
        let below = parent.frame.minY - height - 12
        let above = parent.frame.maxY + 12
        guard let visible = parent.screen?.visibleFrame, below < visible.minY, above + height <= visible.maxY else { return below }
        return above
    }

    func updatePosition(parent: NSWindow) {
        guard let window = window, !isDismissing else { return }
        let parentFrame = parent.frame
        let width = window.frame.size.width
        let height = window.frame.size.height
        let x = parentFrame.origin.x + (parentFrame.size.width - width) / 2
        let y = restingY(for: parent, height: height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
    
    func hide() {
        guard let panel = window, let parent = panel.parent, !isDismissing else { return }
        isDismissing = true
        
        let parentFrame = parent.frame
        let width = panel.frame.size.width
        let height = panel.frame.size.height
        let x = parentFrame.origin.x + (parentFrame.size.width - width) / 2
        let isAbove = panel.frame.minY > parentFrame.minY
        let targetY = isAbove ? parentFrame.maxY - height / 2 : parentFrame.origin.y - height / 2
        
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(NSRect(x: x, y: targetY, width: width, height: height), display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: {
            parent.removeChildWindow(panel)
            panel.orderOut(nil)
            if self.window == panel {
                self.window = nil
            }
            self.isDismissing = false
        })
    }
}
