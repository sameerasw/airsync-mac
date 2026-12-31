//
//  AboutView.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-31.
//

import SwiftUI

struct AboutView: View {
    @State private var timingEnabled = TimingLog.shared.enabled
    @State private var testCount = 100
    @State private var testIntervalMs = 4_000
    @State private var testSize = ClipboardTestPlan.sizes[0]
    @State private var testJitter = false
    @State private var testFailed = false
    @ObservedObject private var clipboardTest = ClipboardTestSender.shared
    @ObservedObject private var ble = BLECentralManager.shared
    @ObservedObject private var appState = AppState.shared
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
                            if enabled {
                                timingLog.start()
                                BLEClockSampler.shared.start()
                                timingEnabled = timingLog.enabled
                            } else {
                                clipboardTest.stop()
                                BLEClockSampler.shared.finish {
                                    timingLog.stop()
                                    timingEnabled = timingLog.enabled
                                }
                            }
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
                            clipboardTest.stop()
                            timingLog.clear()
                            timingEnabled = false
                        }
                    )
                }
                .padding(.horizontal)

                if timingEnabled {
                    clipboardTestControls
                        .padding(.horizontal)
                }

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

    private var currentTransport: String {
        if appState.device != nil && !ble.isAuthenticated { return L("about.timing.test.transport.wifi") }
        if ble.isAuthenticated { return L("about.timing.test.transport.ble") }
        return L("about.timing.test.transport.none")
    }

    private var clipboardTestControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L("about.timing.test.title"))
                .font(.headline)
            Text(String(format: L("about.timing.test.transport"), currentTransport))
                .font(.caption)
            Text(L("about.timing.test.warning"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Stepper(String(format: L("about.timing.test.count"), testCount), value: $testCount, in: 1...ClipboardTestPlan.maxCount, step: 10)
                Stepper(String(format: L("about.timing.test.interval"), testIntervalMs), value: $testIntervalMs,
                        in: Int(ClipboardTestPlan.minIntervalMs)...60_000, step: 500)
            }
            HStack {
                Picker(L("about.timing.test.size"), selection: $testSize) {
                    ForEach(ClipboardTestPlan.sizes, id: \.self) { size in
                        Text("\(size) B").tag(size)
                    }
                }
                .pickerStyle(.segmented)
                Toggle(L("about.timing.test.jitter"), isOn: $testJitter)
            }
            HStack {
                if clipboardTest.running {
                    Text(String(format: L("about.timing.test.progress"), clipboardTest.sent, clipboardTest.total))
                    Spacer()
                    GlassButtonView(label: L("about.timing.test.stop"), systemImage: "stop.fill", action: { clipboardTest.stop() })
                } else {
                    if testFailed {
                        Text(L("about.timing.test.failed"))
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    Spacer()
                    GlassButtonView(label: L("about.timing.test.start"), systemImage: "play.fill", action: {
                        let plan = ClipboardTestPlan(count: testCount, intervalMs: Int64(testIntervalMs),
                                                     jitterMs: testJitter ? Int64(testIntervalMs / 10) : 0, sizeBytes: testSize)
                        testFailed = !clipboardTest.start(plan)
                    })
                }
            }
        }
    }

}
