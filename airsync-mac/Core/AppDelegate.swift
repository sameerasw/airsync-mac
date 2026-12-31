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

    func applicationWillTerminate(_ notification: Foundation.Notification) {
        PhoneLinkManager.shared.closeAllMirrorWindows()
        let group = DispatchGroup()
        group.enter()
        Task { @MainActor in
            await PhoneLinkManager.shared.stop()
            group.leave()
        }
        _ = group.wait(timeout: .now() + 2.0)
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(anyWindowDidBecomeMain(_:)),
            name: NSWindow.didBecomeMainNotification,
            object: nil
        )
    }

    func applicationDidFinishLaunching(_ notification: Foundation.Notification) {
        CrashManager.shared.install()
        // KSCrash monitors SIGPIPE as a fatal signal and replaces the SIG_IGN set in App.init().
        signal(SIGPIPE, SIG_IGN)
        CrashManager.shared.checkAndNotify(mode: AppState.shared.crashReportingMode)

        // Dock icon visibility is now controlled by AppState.hideDockIcon
        AppState.shared.updateDockIconVisibility()
        
        // Initialize Menu Bar Manager
        menuBarManager = MenuBarManager.shared

        // Initialize Quick Share
        _ = QuickShareManager.shared

        // Initialize Samsung Phone Link engine if previously signed in
        PhoneLinkManager.shared.startIfNeeded()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                PhoneLinkManager.shared.setForeground(true)
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                PhoneLinkManager.shared.setForeground(false)
            }
        }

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
        }
        window.isReleasedWhenClosed = false
        window.isReleasedWhenClosed = false
    }




    // Public helper to bring the main window to the current Space and focus it
    func showAndActivateMainWindow() {
        guard let window = mainWindow else { return }

        // An accessory app gets no menu bar and no Cmd-Tab entry, so while a window is open
        // the app runs as a regular one even with "Hide Dock Icon" on; closing the last
        // window turns it back into a menu bar app.
        NSApp.setActivationPolicy(.regular)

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

extension AppDelegate {
    // Minimized windows count: their Dock tile disappears if the app goes accessory
    static func hasOpenAppWindow(excluding window: NSWindow? = nil) -> Bool {
        NSApp.windows.contains {
            $0 !== window && $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized)
        }
    }

    // Any window, not just mainWindow: Mirror, Quick Share and Call windows can be the last one too.
    @objc private func anyWindowWillClose(_ notification: Foundation.Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow.canBecomeMain else { return }
        DispatchQueue.main.async {
            guard AppState.shared.hideDockIcon else { return }
            guard !Self.hasOpenAppWindow(excluding: closingWindow) else { return }
            NSApp.setActivationPolicy(.accessory)
            // A Dock-less app stays the active app after its last window closes, with nothing
            // to show, which is what Cmd-Tab keeps offering. Hiding hands focus to the next app
            // (NSApp.deactivate() does not); showing any window or the menu bar panel unhides it.
            if NSApp.isActive {
                NSApp.hide(nil)
            }
        }
    }

    // Covers every way a window opens (menu bar panel, summon shortcut, Mirror, Quick Share).
    @objc private func anyWindowDidBecomeMain(_ notification: Foundation.Notification) {
        guard NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        // The menu bar only switches to the app's menus on the next activation. Skip it when
        // another app is in front so a window opening in the background doesn't steal focus.
        guard NSApp.isActive else { return }
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}


