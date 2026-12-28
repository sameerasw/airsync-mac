//
//  AboutView.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-31.
//

import SwiftUI

struct AboutView: View {
    @State private var timingEnabled = TimingLog.shared.enabled
    private let timingLog = TimingLog.shared
    let onClose: () -> Void

    var body: some View {

        ZStack {
            VisualEffectBlur(material: .hudWindow, blendingMode: .behindWindow)

            VStack {
                ScrollView {
                    VStack(spacing: 12) {
                        Spacer()

                        Text("About AirSync")
                            .font(.title2)
                            .bold()

                        Text("v\(Bundle.main.appVersion)")

                        // Profile image
                        Image("avatar")
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 100, height: 100)
                            .clipShape(RoundedRectangle(cornerRadius: 20))
                            .padding()

                        Text("Developed by Sameera Wijerathna")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text("With ❤️ from 🇱🇰")
                            .font(.callout)
                            .multilineTextAlignment(.center)

                        Text("AirSync - The forbidden continuity for your Android and mac to work together seamlessly. Keep your phone aside, focus on your work with less distractions.\n\nApps use a secure, encrypted connection to ensure your data stays safe. By default, your connection is limited to your local network, but it can easily be expanded to your private Tailscale or similar secure private network. \n\nMade by a developer who was bored and decided the best way to learn Swift was to build the one app he wished already existed.")
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal)

                        Spacer()

                        HStack{

                            GlassButtonView(
                                label: "How to use?",
                                systemImage: "questionmark.circle",
                                primary: true,
                                action: {
                                    if let url = URL(string: "https://airsync.notion.site") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            )

                            GlassButtonView(
                                label: "Website",
                                systemImage: "globe",
                                action: {
                                    if let url = URL(string: "https://github.com/sameerasw/airsync-mac") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            )

                            GlassButtonView(
                                label: "GitHub",
                                systemImage: "folder",
                                action: {
                                    if let url = URL(string: "https://github.com/sameerasw/airsync-mac") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            )

                            GlassButtonView(
                                label: "Get for Android",
                                systemImage: "iphone.gen3",
                                action: {
                                    if let url = URL(string: "https://play.google.com/store/apps/details?id=com.sameerasw.airsync") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                            )
                        }

                        LicenseView()
                            .padding()

                    }
                    .padding()
                }

                Divider()

                HStack {
                    Toggle(isOn: Binding(
                        get: { timingEnabled },
                        set: { enabled in
                            if enabled { timingLog.start() } else { timingLog.stop() }
                            timingEnabled = timingLog.enabled
                        }
                    )) {
                        VStack(alignment: .leading) {
                            Text(L("about.timing.title"))
                            Text(L("about.timing.description"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    Spacer()

                    GlassButtonView(
                        label: L("about.timing.show"),
                        systemImage: "folder",
                        action: { timingLog.reveal() }
                    )

                    GlassButtonView(
                        label: L("about.timing.clear"),
                        systemImage: "trash",
                        action: {
                            timingLog.clear()
                            timingEnabled = false
                        }
                    )
                }
                .padding(.horizontal)

                HStack {
                    Spacer()

                    GlassButtonView(
                        label: "Reset Onboarding",
                        systemImage: "repeat",
                        action: {
                            if UserDefaults.standard.hasPairedDeviceOnce == true {
                                UserDefaults.standard.hasPairedDeviceOnce = false
                                UserDefaults.standard.resetOnboarding()
                            }
                            WhatsNewTourManager.shared.resetAll()
                        }
                    )

                    GlassButtonView(
                        label: "My Website",
                        systemImage: "link",
                        action: {
                            if let url = URL(string: "https://sameerasw.com") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    )

                    GlassButtonView(
                        label: "OK",
                        action: {
                            onClose()
                        }
                    )
                    .keyboardShortcut(.defaultAction)
                }
                .padding([.horizontal, .bottom])
            }

        }
        .frame(width: 600, height: 600)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .shadow(radius: 20)

    }
}
