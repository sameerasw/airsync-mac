//
//  AppDelegate.swift
//  AirSync
//
//  Created by Sameera Sandakelum on 2025-08-07.
//
import SwiftUI
import Cocoa
import Foundation


final class AppDelegate: NSObject, NSApplicationDelegate {
    var mainWindow: NSWindow?

    // Access the single shared AppDelegate instance
    static var shared: AppDelegate? { NSApp.delegate as? AppDelegate }

    private var menuBarManager: MenuBarManager?

    func applicationWillTerminate() {
        AppState.shared.disconnectDevice()
        if AppState.shared.adbConnected {
            ADBConnector.disconnectADB()
        }
        WebSocketServer.shared.stop()
    }

    func applicationWillFinishLaunching(_ notification: Foundation.Notification) {
        // Info.plist launches the app as .regular and updateDockIconVisibility() switches to
        // .accessory only asynchronously after launch. Set it before launch completes so a
        // Dock-less app never starts out as a regular (Dock + Cmd-Tab) app.
        if AppState.shared.hideDockIcon {
            NSApp.setActivationPolicy(.accessory)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Foundation.Notification) {
        CrashManager.shared.install()
        CrashManager.shared.checkAndNotify(mode: AppState.shared.crashReportingMode)

        // Dock icon visibility is now controlled by AppState.hideDockIcon
        AppState.shared.updateDockIconVisibility()
        
        // Initialize Menu Bar Manager
        menuBarManager = MenuBarManager.shared

        // Initialize Quick Share
        _ = QuickShareManager.shared

        // Register all app shortcuts' global (KeyboardShortcuts/Carbon) handlers, enabled per
        // the user's chosen scope. Carbon hotkey registration — unlike an NSEvent global
        // monitor — doesn't require Accessibility permission.
        ShortcutManager.registerIfNeeded()

        // Require holding Cmd+Q instead of a single press to quit
        QuitHoldManager.registerIfNeeded()

        // Register Services Provider
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if !urls.isEmpty {
            QuickShareManager.shared.transferURLs = urls
            QuickShareManager.shared.startDiscovery(autoTargetName: AppState.shared.device?.name)
            AppState.shared.showingQuickShareTransfer = true
        }
    }

    @objc func handleServices(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            QuickShareManager.shared.transferURLs = urls
            QuickShareManager.shared.startDiscovery(autoTargetName: nil)
            AppState.shared.showingQuickShareTransfer = true
        }
    }

    // Configure and retain main window when captured
    func configureMainWindowIfNeeded(_ window: NSWindow) {
        if mainWindow == nil || mainWindow !== window {
            mainWindow = window
            window.delegate = self
        }
        window.isReleasedWhenClosed = false
        window.isReleasedWhenClosed = false
    }




    // Public helper to bring the main window to the current Space and focus it
    func showAndActivateMainWindow() {
        guard let window = mainWindow else { return }

        if !AppState.shared.hideDockIcon {
            NSApp.setActivationPolicy(.regular)
        }

        window.collectionBehavior.insert(.moveToActiveSpace)
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak window] in
            guard let w = window else { return }
            w.collectionBehavior.insert(.moveToActiveSpace)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

extension AppDelegate: NSWindowDelegate {
    // Any window, not just mainWindow: Mirror, Quick Share and Call windows can be the last one too.
    @objc private func anyWindowWillClose(_ notification: Foundation.Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow.canBecomeMain else { return }
        DispatchQueue.main.async {
            guard AppState.shared.hideDockIcon else { return }
            NSApp.setActivationPolicy(.accessory)
            let hasOtherAppWindow = NSApp.windows.contains { $0 !== closingWindow && $0.isVisible && $0.canBecomeMain }
            // A Dock-less app stays the active app after its last window closes, with nothing
            // to show, which is what Cmd-Tab keeps offering. Hiding hands focus to the next app
            // (NSApp.deactivate() does not); showing any window or the menu bar panel unhides it.
            if !hasOtherAppWindow && NSApp.isActive {
                NSApp.hide(nil)
            }
        }
    }

    func windowDidBecomeMain(_ notification: Foundation.Notification) {
        if let window = (notification as NSNotification).object as? NSWindow,
           window === mainWindow {
            if !AppState.shared.hideDockIcon {
                NSApp.setActivationPolicy(.regular)
            }
        }
    }
}


