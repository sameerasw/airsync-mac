//
//  ScrcpyBaseMirrorView.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-06-04.
//

import SwiftUI
import AppKit
import MetalKit
import UniformTypeIdentifiers

struct ScrcpyBaseMirrorView: View {
    let desktopMode: Bool
    let windowId: String
    let defaultTitle: String
    let defaultIconName: String
    let defaultRatio: CGFloat
    let isDesktopResizeEnabled: Bool

    @Environment(\.dismissWindow) var dismissWindow
    @EnvironmentObject var appState: AppState
    @StateObject private var streamClient = ScrcpyStreamClient.shared
    @State private var isMirroring = false
    @State private var errorMessage: String?
    @State private var session: UUID?
    @State private var windowObservers: [NSObjectProtocol] = []
    @State private var pendingResize: DispatchWorkItem?
    @State private var hasResizedDisplay = false
    @State private var wallpaper: NSImage?
    @State private var isHovering = false
    @State private var isIdleDisconnected = false
    @State private var isAwaitingStart = false
    @State private var hasDockedAtStart = false
    @State private var isDropTargeted = false
    @State private var lockDisconnectTask: Task<Void, Never>?
    @State private var currentWindow: NSWindow?
    @State private var isWindowActive = false
    @State private var navbarController = NavbarWindowController()
    @State private var sideController = SideControlWindowController()
    @StateObject private var dock = MirrorDockController()
    @AppStorage("showMirrorControls") private var showMirrorControls = true
    @AppStorage(LockedMirrorOverlay.disconnectAfterKey) private var disconnectAfterLocked = LockedMirrorOverlay.defaultDisconnectMinutes
    @AppStorage(MirrorDockController.alwaysOnTopKey) private var mirrorAlwaysOnTop = false
    @AppStorage(MirrorDockController.allSpacesKey) private var mirrorOnAllSpaces = false

    private var safeRatio: CGFloat {
        if streamClient.videoWidth > 0 && streamClient.videoHeight > 0 {
            return CGFloat(streamClient.videoWidth) / CGFloat(streamClient.videoHeight)
        }
        return defaultRatio
    }

    private var contentCornerRadius: CGFloat {
        isHovering ? 24 : 0
    }

    private var isStreaming: Bool {
        isMirroring && streamClient.videoWidth > 0
    }

    @ViewBuilder
    private var metalView: some View {
        MetalVideoView(streamClient: streamClient)
            .aspectRatio(safeRatio, contentMode: .fit)
            .overlay {
                if !desktopMode { LockedMirrorOverlay() }
            }
            .cornerRadius(contentCornerRadius)
            .padding(.top, isHovering ? 8 : 0)
            .padding(.horizontal, isHovering ? 8 : 0)
            .padding(.bottom, isHovering ? 20 : 0)
            .opacity(isStreaming ? 1 : 0)
            .blur(radius: isStreaming ? 0 : 20)
            .animation(.spring(response: 0.6, dampingFraction: 0.8), value: isStreaming)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: isHovering)
            .overlay {
                if !isStreaming {
                    connectingView(message: "Loading")
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }
            }
    }

    @ViewBuilder
    private var connectionStatusView: some View {
        connectingView(message: errorMessage ?? "Connecting")
            .cornerRadius(contentCornerRadius)
            .transition(.opacity)
    }

    @ViewBuilder
    private var mainMirrorContent: some View {
        ZStack(alignment: .top) {
            if isAwaitingStart {
                startPromptView
                    .transition(.opacity)
            } else if isIdleDisconnected {
                LockedMirrorOverlay(isDisconnected: true, onReconnect: reconnectAfterIdle)
                    .aspectRatio(safeRatio, contentMode: .fit)
                    .cornerRadius(contentCornerRadius)
                    .transition(.opacity)
            } else if isMirroring {
                metalView
            } else {
                connectionStatusView
            }
        }
    }

    @ViewBuilder
    private var controlsHintView: some View {
        if isHovering {
            Text("⌘B to toggle controls")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundColor(.primary.opacity(0.4))
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Group {
                if !isStreaming {
                    wallpaperView
                        .opacity(0.4)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.8), value: isStreaming)
            .ignoresSafeArea()

            Button(action: {
                showMirrorControls.toggle()
            }) {
                Text("")
            }
            .buttonStyle(.plain)
            .keyboardShortcut("b", modifiers: [.command])
            .frame(width: 0, height: 0)
            .opacity(0)

            VStack(spacing: 0) {
                if isHovering {
                    headerView
                        .frame(height: 36)
                        .clipped()
                        .transition(.opacity)
                        .onHover { hovering in
                            if !hovering && !dock.isDragging {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    isHovering = false
                                    updateWindowUI(isHovering: false)
                                }
                            }
                        }
                }

                mainMirrorContent
                    .onDrop(of: [.fileURL, .plainText], isTargeted: $isDropTargeted) { providers in
                        handleDrop(providers)
                    }
                    .overlay {
                        if isDropTargeted && isMirroring { dropHighlight }
                    }
                    .overlay(alignment: .bottom) {
                        if let notice = streamClient.notice {
                            Text(notice)
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .glassBoxIfAvailable(radius: 14)
                                .padding(12)
                        }
                    }
                    .animation(.easeInOut(duration: 1.25), value: isMirroring)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        if !isHovering {
                            Color.clear
                                .frame(height: 6)
                                .contentShape(Rectangle())
                                .onHover { hovering in
                                    if hovering && dock.dockedEdge == nil {
                                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                            isHovering = true
                                            updateWindowUI(isHovering: true)
                                        }
                                    }
                                }
                        }
                    }

                controlsHintView
            }
            .background(MirrorWindowAccessor(
                hideOnAttach: !desktopMode && UserDefaults.standard.bool(forKey: MirrorDockController.startDockedKey),
                isDocked: { dock.dockedEdge != nil },
                callback: { window in self.setupWindow(window) }
            ))
            .ignoresSafeArea()
            .onAppear {
                let isActive = desktopMode ? AppState.shared.isNativeDesktopMirroring : AppState.shared.isNativeMirroring
                if !isActive {
                    dismissWindow(id: windowId)
                    return
                }
                if !desktopMode && UserDefaults.standard.bool(forKey: MirrorDockController.startDockedKey) {
                    isAwaitingStart = true
                    if let window = currentWindow {
                        window.alphaValue = 0
                        DispatchQueue.main.async { dockAtStartIfNeeded(window) }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if window.alphaValue == 0, dock.dockedEdge == nil { window.alphaValue = 1 }
                        }
                    }
                } else {
                    startMirroring()
                }
            }
        }
        .background(.ultraThinMaterial.opacity(isMirroring ? 0.01 : 1.0))
        .onChange(of: appState.currentDeviceWallpaperBase64, initial: true) { _, newValue in
            wallpaper = newValue.flatMap { Data(base64Encoded: $0) }.flatMap { NSImage(data: $0) }
        }
        .onChange(of: isHovering) { _, newValue in
            updateWindowUI(isHovering: newValue)
        }
        .onChange(of: appState.isAndroidLocked) { _, _ in
            scheduleLockDisconnect()
        }
        .onChange(of: disconnectAfterLocked) { _, _ in
            scheduleLockDisconnect()
        }
        .onChange(of: isMirroring) { _, newValue in
            if !newValue { isHovering = false }
            updateNavbarVisibility()
        }
        .onChange(of: isWindowActive) { _, _ in
            updateNavbarVisibility()
        }
        .onChange(of: showMirrorControls) { _, _ in
            updateNavbarVisibility()
        }
        .onChange(of: mirrorAlwaysOnTop) { _, _ in
            dock.updatePlacement()
            updateNavbarVisibility()
        }
        .onChange(of: mirrorOnAllSpaces) { _, _ in
            dock.updatePlacement()
        }
        .onChange(of: dock.dockedEdge) { _, edge in
            if edge != nil { isHovering = false }
            updateNavbarVisibility()
            if edge == nil { focusMirrorView() }
        }
        .onChange(of: streamClient.videoWidth) { _, newValue in
            updateWindowConstraints(width: newValue, height: streamClient.videoHeight)
        }
        .onChange(of: streamClient.videoHeight) { _, newValue in
            updateWindowConstraints(width: streamClient.videoWidth, height: newValue)
        }
        .onChange(of: streamClient.deviceName) { _, newValue in
            currentWindow?.title = newValue
        }
        .frame(minWidth: isDesktopResizeEnabled ? 400 : 200, minHeight: isDesktopResizeEnabled ? 250 : 300)
        .overlay {
            if let edge = dock.dockedEdge {
                MirrorDockHandle(edge: edge, dock: dock)
            }
        }
        .ignoresSafeArea()
        .onDisappear {
            navbarController.hide()
            sideController.hide()
            stopMirroring()
        }
    }

    private var dropHighlight: some View {
        RoundedRectangle(cornerRadius: max(contentCornerRadius, 16))
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .background(Color.accentColor.opacity(0.18), in: RoundedRectangle(cornerRadius: max(contentCornerRadius, 16)))
            .overlay {
                Label(L("mirror.drop.send"), systemImage: "square.and.arrow.down")
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassBoxIfAvailable(radius: 14)
            }
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private var wallpaperView: some View {
        Group {
            if let wallpaper {
                Image(nsImage: wallpaper)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .blur(radius: 15)
            } else {
                Color.clear
            }
        }
    }

    private var headerView: some View {
        ZStack {
            if !desktopMode {
                MirrorDragArea(dock: dock)
            } else if #available(macOS 15.0, *) {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
            }

            HStack {
                Spacer()

                Text(isMirroring ? streamClient.deviceName : defaultTitle)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundColor(.primary.opacity(0.7))

                Spacer()
            }
            .allowsHitTesting(false)

            HStack {
                Spacer()
                Button {
                    ScrcpyServerManager.shared.toggleMediaGrid()
                } label: {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(appState.isMediaGridOpen ? .accentColor : .primary.opacity(0.7))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("mirror.recentMedia"))
                ScreenshotDragButton()
                .padding(.trailing, 10)
            }
        }
        .frame(height: 36)
        .background(Color.clear)
    }

    private func connectingView(message: String) -> some View {
        VStack(spacing: 24) {
            VStack {
                Image(systemName: defaultIconName)
                    .font(.system(size: 40))
                    .foregroundColor(.accentColor)

                ProgressView()
            }

            Text(message)
                .font(.system(size: 16, weight: .medium, design: .rounded))
                .foregroundColor(.primary.opacity(0.8))
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            if errorMessage != nil {
                Button(action: startMirroring) {
                    Text("Retry Connection")
                        .font(.headline)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 10)
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func setupWindow(_ window: NSWindow) {
        self.currentWindow = window
        if !desktopMode, !hasDockedAtStart, UserDefaults.standard.bool(forKey: MirrorDockController.startDockedKey) {
            window.alphaValue = 0
        }
        window.backgroundColor = NSColor.clear
        window.isOpaque = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = NSWindow.TitleVisibility.hidden
        window.isMovableByWindowBackground = false
        window.isRestorable = false
        if desktopMode {
            window.level = UserDefaults.standard.scrcpyOnTop ? .floating : .normal
        }
        if !desktopMode && UserDefaults.standard.manualPosition {
            applyManualPosition(to: window)
        }

        window.standardWindowButton(.closeButton)?.isHidden = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.isMovable = false

        window.title = isMirroring ? streamClient.deviceName : defaultTitle

        if !isDesktopResizeEnabled && isMirroring && streamClient.videoWidth > 0 {
            window.contentAspectRatio = NSSize(width: CGFloat(streamClient.videoWidth), height: CGFloat(streamClient.videoHeight))
        }

        if !desktopMode {
            dock.attach(to: window)
            dock.onSettled = { updateNavbarVisibility() }
            dock.onHandleClick = { beginFromDock() }
            dockAtStartIfNeeded(window)
        }
        observeWindow(window)
        self.isWindowActive = window.isKeyWindow
    }

    private func dockAtStartIfNeeded(_ window: NSWindow) {
        guard !desktopMode, !hasDockedAtStart, UserDefaults.standard.bool(forKey: MirrorDockController.startDockedKey) else { return }
        dock.attach(to: window)
        dock.dockInitially()
        hasDockedAtStart = dock.dockedEdge != nil
        print("[mirror-dock] dockAtStart docked=\(hasDockedAtStart) frame=\(window.frame)")
    }

    private func applyManualPosition(to window: NSWindow) {
        let coordinates = UserDefaults.standard.manualPositionCoords.compactMap { Double($0) }
        guard coordinates.count == 2, let screen = NSScreen.screens.first else { return }
        window.setFrameTopLeftPoint(NSPoint(x: coordinates[0], y: screen.frame.maxY - coordinates[1]))
    }

    private func observeWindow(_ window: NSWindow) {
        windowObservers.forEach { NotificationCenter.default.removeObserver($0) }

        func observe(_ name: NSNotification.Name, _ handler: @escaping @MainActor (NSWindow) -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak window] _ in
                MainActor.assumeIsolated {
                    if let window { handler(window) }
                }
            }
        }

        windowObservers = [
            observe(NSWindow.willCloseNotification) { window in
                dock.reset()
                hasDockedAtStart = false
                if !desktopMode, UserDefaults.standard.bool(forKey: MirrorDockController.startDockedKey) {
                    window.alphaValue = 0
                }
                if desktopMode {
                    AppState.shared.isNativeDesktopMirroring = false
                } else {
                    AppState.shared.isNativeMirroring = false
                }
                stopMirroring()
            },
            observe(NSWindow.didChangeOcclusionStateNotification) { window in
                if window.occlusionState.contains(.visible) { dockAtStartIfNeeded(window) }
            },
            observe(NSWindow.didMoveNotification) { window in
                navbarController.updatePosition(parent: window)
                sideController.updatePosition(parent: window)
            },
            observe(NSWindow.didResizeNotification) { window in
                navbarController.updatePosition(parent: window)
                sideController.updatePosition(parent: window)
                if isDesktopResizeEnabled { scheduleDisplayResize(window) }
                dock.reposition()
            },
            observe(NSWindow.didBecomeKeyNotification) { _ in isWindowActive = true },
            observe(NSWindow.didResignKeyNotification) { _ in
                isWindowActive = false
                dock.windowResignedKey()
            }
        ]
    }

    private func scheduleDisplayResize(_ window: NSWindow) {
        pendingResize?.cancel()
        let work = DispatchWorkItem { [weak window] in
            guard isMirroring, let contentView = window?.contentView else { return }
            let size = contentView.convertToBacking(contentView.bounds).size
            ScrcpyControlClient.shared.sendResizeDisplay(width: UInt16(size.width) & ~7, height: UInt16(size.height) & ~7)
            hasResizedDisplay = true
        }
        pendingResize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func updateWindowUI(isHovering: Bool) {
        guard let window = currentWindow else { return }
        window.isMovable = desktopMode && isHovering

        window.standardWindowButton(.closeButton)?.isHidden = !isHovering
        window.standardWindowButton(.miniaturizeButton)?.isHidden = !isHovering
        window.standardWindowButton(.zoomButton)?.isHidden = true
    }

    private func updateWindowConstraints(width: UInt32, height: UInt32) {
        guard !isDesktopResizeEnabled else { return }
        guard width > 0 && height > 0 else { return }
        currentWindow?.contentAspectRatio = NSSize(width: CGFloat(width), height: CGFloat(height))
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        guard isMirroring else { return false }

        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if !fileProviders.isEmpty {
            let group = DispatchGroup()
            let collected = NSMutableArray()
            for provider in fileProviders {
                group.enter()
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url, url.isFileURL { synchronized(collected) { collected.add(url) } }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                let urls = collected.compactMap { $0 as? URL }
                guard !urls.isEmpty else { return }
                ScrcpyServerManager.shared.importFiles(urls, streamClient: streamClient)
            }
            return true
        }

        let textProviders = providers.filter { $0.canLoadObject(ofClass: NSString.self) }
        guard !textProviders.isEmpty else { return false }
        for provider in textProviders {
            _ = provider.loadObject(ofClass: NSString.self) { text, _ in
                guard let text = text as? String, !text.isEmpty else { return }
                DispatchQueue.main.async { AppState.shared.sendClipboardToAndroid(text: text) }
            }
        }
        return true
    }

    private func beginFromDock() {
        guard isAwaitingStart else { return }
        withAnimation(.easeInOut(duration: 0.25)) { isAwaitingStart = false }
        startMirroring()
    }

    private var startPromptView: some View {
        Button(action: beginFromDock) {
            VStack(spacing: 16) {
                Image(systemName: defaultIconName)
                    .font(.system(size: 40))
                    .foregroundColor(.accentColor)
                Image(systemName: "play.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .padding(12)
                    .background(Color.accentColor.opacity(0.18), in: Circle())
                Text(L("mirror.startPrompt"))
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                    .foregroundColor(.primary.opacity(0.8))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func startMirroring() {
        errorMessage = nil
        session = ScrcpyServerManager.shared.startMirroringSession(appState: AppState.shared, streamClient: streamClient, desktopMode: desktopMode) { state in
            switch state {
            case .connecting:
                errorMessage = nil
                isMirroring = false
            case .streaming:
                isMirroring = true
                if hasResizedDisplay, let currentWindow { scheduleDisplayResize(currentWindow) }
            case .failed(let message):
                errorMessage = message
                isMirroring = false
            }
        }
    }

    private func scheduleLockDisconnect() {
        lockDisconnectTask?.cancel()
        lockDisconnectTask = nil
        guard !desktopMode, appState.isAndroidLocked, !isIdleDisconnected, disconnectAfterLocked > 0 else { return }
        let delay = Duration.seconds(disconnectAfterLocked * 60)
        lockDisconnectTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, appState.isAndroidLocked else { return }
            stopMirroring()
            withAnimation(.easeInOut(duration: 0.25)) { isIdleDisconnected = true }
        }
    }

    private func reconnectAfterIdle() {
        withAnimation(.easeInOut(duration: 0.25)) { isIdleDisconnected = false }
        startMirroring()
        scheduleLockDisconnect()
    }

    private func stopMirroring() {
        lockDisconnectTask?.cancel()
        lockDisconnectTask = nil
        pendingResize?.cancel()
        ScrcpyServerManager.shared.stopMirroringSession(session, streamClient: streamClient)
        isMirroring = false
    }

    private func focusMirrorView() {
        func find(in view: NSView) -> MTKView? {
            view as? MTKView ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        guard let window = currentWindow, let content = window.contentView, let mirrorView = find(in: content) else { return }
        window.makeFirstResponder(mirrorView)
    }

    private func updateNavbarVisibility() {
        guard let window = currentWindow else { return }
        let isActive = isWindowActive && window.isKeyWindow && NSApp.isActive
        if isActive && isMirroring && showMirrorControls && dock.dockedEdge == nil && !dock.isMoving {
            navbarController.show(parent: window, isMirroring: isMirroring)
            sideController.show(parent: window, isMirroring: isMirroring)
        } else {
            navbarController.hide()
            sideController.hide()
        }
    }
}

private func synchronized<T>(_ lock: AnyObject, _ body: () -> T) -> T {
    objc_sync_enter(lock)
    defer { objc_sync_exit(lock) }
    return body()
}
