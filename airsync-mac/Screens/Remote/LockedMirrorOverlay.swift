//
//  LockedMirrorOverlay.swift
//  AirSync
//

import SwiftUI

struct LockedMirrorOverlay: View {
    static let disconnectAfterKey = "mirrorDisconnectAfterLockedMinutes"
    static let defaultDisconnectMinutes = 5
    static let disconnectOptions = [0, 1, 5, 10, 30]

    var isDisconnected = false
    var onReconnect: () -> Void = {}

    @ObservedObject private var appState = AppState.shared
    @AppStorage("showMirrorLockedState") private var isEnabled = false
    @State private var isRevealed = false
    @State private var wallpaper: NSImage?

    private var isCovering: Bool {
        isDisconnected || (isEnabled && appState.isAndroidLocked && !isRevealed)
    }

    var body: some View {
        ZStack {
            if isCovering {
                cover
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if isDisconnected {
                            onReconnect()
                        } else {
                            ScrcpyServerManager.shared.unlockDevice()
                            isRevealed = true
                        }
                    }
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isCovering)
        .onChange(of: appState.isAndroidLocked) { _, isLocked in
            if !isLocked { isRevealed = false }
        }
        .onChange(of: appState.currentDeviceWallpaperBase64, initial: true) { _, base64 in
            wallpaper = base64
                .flatMap { Data(base64Encoded: $0.stripBase64Prefix()) }
                .flatMap { NSImage(data: $0) }
        }
    }

    private var cover: some View {
        ZStack {
            Color.black

            if let wallpaper {
                Color.clear
                    .overlay {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 12, opaque: true)
                            .opacity(0.5)
                    }
                    .clipped()
            }

            GeometryReader { geometry in
                VStack(spacing: 16) {
                    TimeView()
                        .frame(height: geometry.size.height / 2)

                    Spacer()

                    Text(L(isDisconnected ? "mirror.locked.tapToReconnect" : "mirror.locked.unlockPhone"))
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .multilineTextAlignment(.center)
                        .opacity(0.8)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    VStack(spacing: 14) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 36, weight: .semibold))
                        if isDisconnected {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 18, weight: .semibold))
                                .padding(10)
                                .background(.white.opacity(0.18), in: Circle())
                        }
                    }
                }
                .foregroundStyle(.white)
            }
        }
    }
}
