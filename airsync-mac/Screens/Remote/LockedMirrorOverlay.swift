//
//  LockedMirrorOverlay.swift
//  AirSync
//

import SwiftUI

struct LockedMirrorOverlay: View {
    @ObservedObject private var appState = AppState.shared
    @AppStorage("showMirrorLockedState") private var isEnabled = false
    @State private var isRevealed = false
    @State private var wallpaper: NSImage?

    private var isCovering: Bool {
        isEnabled && appState.isAndroidLocked && !isRevealed
    }

    var body: some View {
        ZStack {
            if isCovering {
                cover
                    .contentShape(Rectangle())
                    .onTapGesture {
                        ScrcpyServerManager.shared.unlockDevice()
                        isRevealed = true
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

                    Text(L("mirror.locked.unlockPhone"))
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .multilineTextAlignment(.center)
                        .opacity(0.8)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 32)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 36, weight: .semibold))
                }
                .foregroundStyle(.white)
            }
        }
    }
}
