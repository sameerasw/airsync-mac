//
//  MirroringSettingsView.swift
//  AirSync
//
//  Created by Sameera Sandakelum on 2026-05-20.
//

import SwiftUI
import AppKit

struct MirroringSettingsView: View {
    @ObservedObject var appState = AppState.shared
    @ObservedObject var phoneLink = PhoneLinkManager.shared
    @AppStorage("scrcpyOnTop") private var scrcpyOnTop = false
    @AppStorage("stayAwake") private var stayAwake = false
    @AppStorage("turnScreenOff") private var turnScreenOff = false
    @AppStorage("noAudio") private var noAudio = false
    @AppStorage("manualPosition") private var manualPosition = false
    @AppStorage("continueApp") private var continueApp = false
    @AppStorage("directKeyInput") private var directKeyInput = true
    @AppStorage("scrcpyDesktopDpi") private var scrcpyDesktopDpi = ""
    @AppStorage(PackageManager.storageKey) private var packageManagerRaw = PackageManager.homebrew.rawValue

    @State private var tempBitrate: Double = 4.00
    @State private var tempResolution: Double = 1200.00
    @State private var isDragging = false
    @State private var isDraggingBitrate = false
    @State private var isDraggingResolution = false
    @State private var xCoords: String = "0"
    @State private var yCoords: String = "0"

    @AppStorage("swapCmdAndCtrl") private var swapCmdAndCtrl = true
    @AppStorage("showMirrorControls") private var showMirrorControls = true
    @AppStorage("showMirrorLockedState") private var showMirrorLockedState = false
    @AppStorage(MirrorDockController.hoverInteractionsKey) private var dockHoverInteractions = false
    @AppStorage(MirrorDockController.sensitivityKey) private var dockSensitivity = MirrorDockController.Sensitivity.edge
    @AppStorage(MirrorDockController.hoverHintKey) private var dockHoverHint = false
    @AppStorage(MirrorDockController.alwaysOnTopKey) private var mirrorAlwaysOnTop = false
    @AppStorage(MirrorDockController.allSpacesKey) private var mirrorOnAllSpaces = false
    @AppStorage(MirrorDockController.startDockedKey) private var startDocked = false
    @AppStorage(LockedMirrorOverlay.disconnectAfterKey) private var disconnectAfterLocked = LockedMirrorOverlay.defaultDisconnectMinutes
    @AppStorage(MirrorDockController.pressureKey) private var dockPressure = MirrorDockController.defaultPressure

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if appState.isSamsungDevice || phoneLink.isRunning {
                    samsungPhoneLinkBanner
                }
                if appState.isPlus {
                    unlockedMirroringViewContent
                } else {
                    if phoneLink.isRunning || appState.isSamsungDevice {
                        mirroringProtocolPickerCard
                    }
                    androidMirroringSection
                    lockedMirroringViewContent
                }
            }
            .padding()
        }
        .onAppear {
            tempBitrate = Double(AppState.shared.scrcpyBitrate)
            tempResolution = Double(AppState.shared.scrcpyResolution)
            let coords = UserDefaults.standard.manualPositionCoords
            xCoords = coords.indices.contains(0) ? coords[0] : "0"
            yCoords = coords.indices.contains(1) ? coords[1] : "0"
        }
    }

    private var samsungPhoneLinkBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.title2)
                .foregroundColor(.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text("Samsung Device Detected — Phone Link Mirroring Active")
                    .font(.headline)
                Text("Samsung devices mirror natively via the Phone Link protocol without ADB or scrcpy.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Button("Manage Phone Link") {
                appState.selectedSettingsTab = .samsungPhoneLink
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    private var androidMirroringSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection(title: L("settings.mirroring.androidMirroring"), icon: "keyboard")
            
            VStack(spacing: 12) {
                SettingsToggleView(
                    name: L("settings.mirroring.swapCmdCtrl"),
                    icon: "arrow.triangle.2.circlepath",
                    isOn: $swapCmdAndCtrl
                )
                
                SettingsToggleView(
                    name: L("settings.mirroring.showMirrorControls"),
                    icon: "sidebar.left",
                    isOn: $showMirrorControls
                )

                SettingsToggleView(
                    name: L("settings.mirroring.lockedState"),
                    icon: "lock.iphone",
                    isOn: $showMirrorLockedState
                )

                HStack {
                    Label(L("settings.mirroring.disconnectAfterLocked"), systemImage: "lock.rotation")
                    Spacer()
                    Picker("", selection: $disconnectAfterLocked) {
                        ForEach(LockedMirrorOverlay.disconnectOptions, id: \.self) { minutes in
                            Text(minutes == 0
                                 ? L("settings.mirroring.disconnectAfterLocked.never")
                                 : String(format: L("settings.mirroring.disconnectAfterLocked.minutes"), minutes))
                                .tag(minutes)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }

                SettingsToggleView(
                    name: L("settings.mirroring.alwaysOnTop"),
                    icon: "pin",
                    isOn: $mirrorAlwaysOnTop
                )

                SettingsToggleView(
                    name: L("settings.mirroring.showOnAllSpaces"),
                    icon: "square.on.square",
                    isOn: $mirrorOnAllSpaces
                )
            }
            .padding()
            .glassBoxIfAvailable(radius: 18)

            VStack(spacing: 12) {
                SettingsToggleView(
                    name: L("settings.mirroring.startDocked"),
                    icon: "dock.rectangle",
                    isOn: $startDocked
                )

                SettingsToggleView(
                    name: L("settings.mirroring.hoverInteractions"),
                    icon: "cursorarrow.motionlines",
                    isOn: $dockHoverInteractions
                )

                if dockHoverInteractions {
                    HStack {
                        Label(L("settings.mirroring.sensitivity"), systemImage: "dial.medium")
                        Spacer()
                        Picker("", selection: $dockSensitivity) {
                            ForEach(MirrorDockController.Sensitivity.allCases, id: \.self) { option in
                                Text(L("settings.mirroring.sensitivity.\(option.rawValue)")).tag(option)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.large)
                        .fixedSize()
                    }

                    if dockSensitivity == .pressure {
                        HStack {
                            Label(L("settings.mirroring.sensitivity.pressure"), systemImage: "hand.point.up.left")
                            Spacer()
                            Slider(value: $dockPressure, in: MirrorDockController.pressureRange)
                                .focusable(false)
                                .frame(maxWidth: 150)
                        }
                    }

                    SettingsToggleView(
                        name: L("settings.mirroring.hoverHint"),
                        icon: "drop",
                        isOn: $dockHoverHint
                    )
                }
            }
            .padding()
            .glassBoxIfAvailable(radius: 18)
        }
    }

    private var mirroringProtocolPickerCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("settings.mirroring.defaultMode"), systemImage: "iphone")
                Spacer()
                Picker("", selection: $appState.mirroringProtocolMode) {
                    Text(L("settings.mirroring.scrcpy.title")).tag(MirroringProtocolMode.scrcpy)
                    Text(L("settings.mirroring.native.title")).tag(MirroringProtocolMode.androidNative)
                    Text("Samsung Phone Link").tag(MirroringProtocolMode.samsungPhoneLink)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
            }

            switch appState.mirroringProtocolMode {
            case .scrcpy:
                Text(L("settings.mirroring.scrcpy.info"))
                    .font(.caption)
            case .androidNative:
                Text(L("settings.mirroring.native.info"))
                    .font(.caption)
            case .samsungPhoneLink:
                HStack {
                    Text("Uses Microsoft Phone Link (Link to Windows) protocol — non-ADB, no scrcpy required.")
                        .font(.caption)
                    Spacer()
                    if !phoneLink.canMirror {
                        Button("Connect Phone Link…") {
                            appState.selectedSettingsTab = .samsungPhoneLink
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    private var unlockedMirroringViewContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            mirroringProtocolPickerCard

            VStack(spacing: 16) {
                HStack{
                    Label(L("settings.mirroring.desktop.defaultMode"), systemImage: "desktopcomputer")
                    Spacer()
                    Picker("", selection: $appState.desktopMirroringProtocolMode) {
                        Text(L("settings.mirroring.scrcpy.title")).tag(MirroringProtocolMode.scrcpy)
                        Text(L("settings.mirroring.native.title")).tag(MirroringProtocolMode.androidNative)
                        Text("Samsung Phone Link").tag(MirroringProtocolMode.samsungPhoneLink)
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.large)
                }

                switch appState.desktopMirroringProtocolMode {
                case .scrcpy:
                    Text("Launches desktop mode via the scrcpy binary.")
                        .font(.caption)
                case .androidNative:
                    Text("Uses the built-in stream for desktop mode — no scrcpy binary required.")
                        .font(.caption)
                case .samsungPhoneLink:
                    Text("Uses Samsung Phone Link (Link to Windows) for native non-ADB mirroring.")
                        .font(.caption)
                }
            }
            .padding()
            .glassBoxIfAvailable(radius: 18)

            HStack {
                Label(L("settings.mirroring.packageManager"), systemImage: "shippingbox")
                Spacer()
                Picker("", selection: $packageManagerRaw) {
                    ForEach(PackageManager.allCases) { manager in
                        Text(manager.displayName).tag(manager.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.large)
                .fixedSize()
            }
            .padding()
            .glassBoxIfAvailable(radius: 18)

            androidMirroringSection

            headerSection(title: L("settings.mirroring.appMirroring"), icon: "apps.iphone.badge.plus")

            VStack(spacing: 16) {
                HStack {
                    Label(L("settings.mirroring.enableAppMirroring"), systemImage: "apps.iphone.badge.plus")
                    Spacer()
                    Toggle("", isOn: $appState.mirroringPlus)
                        .toggleStyle(.switch)
                }

                Divider()

                VStack(spacing: 12) {
                    HStack {
                        Text(L("settings.mirroring.videoBitrate"))
                        Spacer()

                        Slider(
                            value: $tempBitrate,
                            in: 1...12,
                            step: 1,
                            onEditingChanged: { editing in
                                if !editing {
                                    AppState.shared.scrcpyBitrate = Int(tempBitrate)
                                }
                                if editing {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                                } else {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                                }
                                isDraggingBitrate = editing
                                isDragging = editing
                            }
                        )
                        .focusable(false)
                        .frame(maxWidth: 150)
                        .onChange(of: tempBitrate) { oldValue, newValue in
                            guard isDraggingBitrate else { return }
                            if newValue != oldValue {
                                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .default)
                            }
                        }

                        Text(String(format: L("settings.mirroring.bitrateFormat"), AppState.shared.scrcpyBitrate))
                            .monospacedDigit()
                            .foregroundColor(isDragging ? .accentColor : .secondary)
                            .frame(width: 60, alignment: .leading)
                    }

                    HStack {
                        Text(L("settings.mirroring.maxSize"))
                        Spacer()

                        Slider(
                            value: $tempResolution,
                            in: 800...2600,
                            step: 200,
                            onEditingChanged: { editing in
                                if !editing {
                                    AppState.shared.scrcpyResolution = Int(tempResolution)
                                }
                                if editing {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                                } else {
                                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .default)
                                }
                                isDraggingResolution = editing
                                isDragging = editing
                            }
                        )
                        .focusable(false)
                        .frame(maxWidth: 150)
                        .onChange(of: tempResolution) { oldValue, newValue in
                            guard isDraggingResolution else { return }
                            if newValue != oldValue {
                                NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .default)
                            }
                        }

                        Text("\(AppState.shared.scrcpyResolution)")
                            .monospacedDigit()
                            .foregroundColor(isDragging ? .accentColor : .secondary)
                            .frame(width: 60, alignment: .leading)
                    }

                    SettingsToggleView(name: L("settings.mirroring.stayOnTop"), icon: "inset.filled.toptrailing.rectangle.portrait", isOn: $scrcpyOnTop)

                    SettingsToggleView(name: L("settings.mirroring.stayAwake"), icon: "cup.and.heat.waves", isOn: $stayAwake)

                    SettingsToggleView(name: L("settings.mirroring.blankDisplay"), icon: "iphone.gen3.slash", isOn: $turnScreenOff)

                    SettingsToggleView(name: L("settings.mirroring.noAudio"), icon: "speaker.slash", isOn: $noAudio)

                    SettingsToggleView(name: L("settings.mirroring.continueApp"), icon: "arrow.turn.up.forward.iphone", isOn: $continueApp)

                    SettingsToggleView(name: L("settings.mirroring.directKeyboardInput"), icon: "keyboard.chevron.compact.down", isOn: $directKeyInput)

                    HStack {
                        Text(L("settings.mirroring.dpi"))
                        Spacer()
                        TextField(L("settings.mirroring.dpi"), text: Binding(
                            get: { UserDefaults.standard.scrcpyDesktopDpi },
                            set: { newValue in
                                UserDefaults.standard.scrcpyDesktopDpi = newValue.filter { "0123456789".contains($0) }
                            }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 60)
                    }

                    HStack {
                        Text(L("settings.mirroring.manualPosition"))
                        Spacer()

                        TextField(L("settings.mirroring.x"), text: $xCoords)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: xCoords) { oldValue, newValue in
                                xCoords = newValue.filter { "0123456789".contains($0) }
                            }
                            .disabled(!manualPosition)

                        TextField(L("settings.mirroring.y"), text: $yCoords)
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: yCoords) { oldValue, newValue in
                                yCoords = newValue.filter { "0123456789".contains($0) }
                            }
                            .disabled(!manualPosition)

                        GlassButtonView(
                            label: L("settings.mirroring.set"),
                            action: {
                                UserDefaults.standard.manualPositionCoords = [xCoords, yCoords]
                            }
                        )
                        .disabled(xCoords.isEmpty || yCoords.isEmpty || !manualPosition)

                        Toggle("", isOn: $manualPosition)
                            .toggleStyle(.switch)
                    }
                }
            }
            .padding()
            .glassBoxIfAvailable(radius: 18)
        }
    }

    private var lockedMirroringViewContent: some View {
        VStack(spacing: 20) {
            Image(systemName: "apps.iphone.badge.plus")
                .font(.system(size: 64))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 40)
                .padding(.bottom, 10)

            PlusFeaturePopover(message: L("settings.mirroring.plusFeatureMessage"))
                .background(Color.secondary.opacity(0.05))
                .cornerRadius(12)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.1), lineWidth: 1)
                )
                .padding(.bottom, 40)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func headerSection(title: String, icon: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(Color.accentColor)
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 8)
    }
}

