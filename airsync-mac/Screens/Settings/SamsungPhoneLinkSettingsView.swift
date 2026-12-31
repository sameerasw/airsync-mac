import AppKit
import PhoneLinkEngine
import PhoneLinkKit
import SwiftUI

/// Settings pane for Samsung Phone Link (Link to Windows) connection, Microsoft account sign-in,
/// QR code pairing, device management, and native non-ADB screen mirroring preferences.
struct SamsungPhoneLinkSettingsView: View {
    @ObservedObject var appState = AppState.shared
    @ObservedObject var phoneLink = PhoneLinkManager.shared

    @State private var showingSignInSheet = false
    @State private var showingPairingSheet = false
    @State private var confirmingSignOut = false
    @State private var accountName: String?

    var body: some View {
        let controller = phoneLink.controller
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerSection(title: "Samsung Phone Link", icon: "laptopcomputer.and.iphone")

                accountCard(controller: controller)
                devicesCard(controller: controller)
                callsCard
                mirroringCard(controller: controller)
            }
            .padding()
        }
        .onAppear {
            accountName = controller.pairing.accountName()
            if phoneLink.isRunning {
                controller.reloadPhones()
                phoneLink.screenMirroring.reload()
            }
        }
        .onChange(of: controller.phase) { _, newPhase in
            accountName = controller.pairing.accountName()
            if case .webSignIn = newPhase {
                showingSignInSheet = true
            } else if case .selectingPhone = newPhase {
                showingSignInSheet = true
            } else if newPhase == .running {
                showingSignInSheet = false
                showingPairingSheet = false
                phoneLink.screenMirroring.reload()
            }
        }
        .sheet(isPresented: $showingSignInSheet) {
            PhoneLinkSignInSheet(
                controller: controller,
                pairing: phoneLink.pairing,
                onDismiss: { showingSignInSheet = false }
            )
        }
        .sheet(isPresented: $showingPairingSheet) {
            VStack(spacing: 16) {
                PairingView(onCancel: {
                    phoneLink.pairing.cancel()
                    showingPairingSheet = false
                })
                .environment(phoneLink.pairing)
            }
            .padding(24)
            .frame(width: 440, height: 500)
        }
        .alert("Sign Out of Phone Link?", isPresented: $confirmingSignOut) {
            Button("Sign Out", role: .destructive) {
                Task {
                    await phoneLink.signOut()
                    accountName = controller.pairing.accountName()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("AirSync will stop connecting to your Samsung phone over Phone Link. Your phone stays linked to your Microsoft account.")
        }
    }

    // MARK: - Account Card

    @ViewBuilder
    private func accountCard(controller: EngineController) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(accountName ?? "Microsoft Account")
                        .font(.headline)
                    Text(phaseDescription(controller.phase, connected: controller.connected))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Spacer()

                switch controller.phase {
                case .idle, .signedOut, .accountRemoved, .failed:
                    Button("Sign In & Connect") {
                        phoneLink.start()
                        showingSignInSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                case .starting:
                    ProgressView()
                        .controlSize(.small)
                case .webSignIn, .selectingPhone:
                    Button("Continue Setup…") {
                        showingSignInSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                case .running:
                    Button("Sign Out…") {
                        confirmingSignOut = true
                    }
                    .disabled(!controller.canSignOut)
                }
            }

            if case let .failed(message) = controller.phase {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
            } else if let err = phoneLink.lastError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
            }

            Divider()

            SettingsToggleView(
                name: "Auto-connect Phone Link on launch",
                icon: "bolt.horizontal",
                isOn: $phoneLink.autoConnectEnabled
            )

            SettingsToggleView(
                name: "Sync clipboard (text & images) via Phone Link",
                icon: "clipboard",
                isOn: Binding(
                    get: { phoneLink.settings.sharesClipboard },
                    set: { phoneLink.settings.sharesClipboard = $0 }
                )
            )
            .disabled(!phoneLink.settings.clipboardToggleApplies)
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    // MARK: - Devices Card

    @ViewBuilder
    private func devicesCard(controller: EngineController) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Linked Phones", systemImage: "iphone")
                    .font(.headline)
                Spacer()
                if phoneLink.isRunning || controller.phase == .selectingPhone {
                    Button("Refresh") {
                        phoneLink.reloadPhones()
                    }
                    .controlSize(.small)
                }
                Button("Pair New Phone…") {
                    if controller.phase == .idle || controller.phase == .signedOut {
                        phoneLink.start()
                        showingSignInSheet = true
                    } else {
                        showingPairingSheet = true
                    }
                }
                .controlSize(.small)
            }

            if controller.phones.isEmpty {
                Text("Sign in with the Microsoft account used by Link to Windows on your Samsung phone, or pair a new phone with QR code.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                let selectedId = controller.phone?.id ?? controller.phones.first(where: \.selected)?.id
                ForEach(controller.phones, id: \.id) { phone in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(phone.name)
                                .font(.body.weight(.medium))
                            if let model = phone.model, model != phone.name {
                                Text(model)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        if phone.id == selectedId {
                            Label(controller.connected ? "Connected" : "In Use", systemImage: controller.connected ? "checkmark.circle.fill" : "circle.dotted")
                                .font(.caption)
                                .foregroundColor(controller.connected ? .green : .secondary)
                        } else {
                            Button("Use This Phone") {
                                phoneLink.selectPhone(phone.id)
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let device = appState.device {
                Divider()
                let isMarkedSamsung = device.isSamsung
                let isExplicit = !device.deviceId.isEmpty && appState.samsungPhoneLinkDeviceIds.contains(device.deviceId)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Current AirSync device: \(device.name)")
                            .font(.subheadline.weight(.medium))
                        Text(isMarkedSamsung
                             ? "Using native Phone Link mirroring (non-ADB, no scrcpy)."
                             : "Not detected as Samsung. Toggle to force Phone Link mirroring for this device.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if !device.deviceId.isEmpty {
                        Toggle("", isOn: Binding(
                            get: { isMarkedSamsung },
                            set: { enabled in
                                if enabled {
                                    appState.samsungPhoneLinkDeviceIds.insert(device.deviceId)
                                } else if isExplicit {
                                    appState.samsungPhoneLinkDeviceIds.remove(device.deviceId)
                                }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(isMarkedSamsung && !isExplicit)
                    }
                }
            }
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    // MARK: - Calls & Bluetooth Card

    @ViewBuilder
    private var callsCard: some View {
        let settings = phoneLink.settings
        let callControl = phoneLink.callControl
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Calls & Bluetooth", systemImage: "phone.connection")
                    .font(.headline)
                Spacer()
                if callControl.isEnabled {
                    Text(callControl.statusText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if let history = settings.callingState, history.access != .unsupported {
                SettingsToggleView(
                    name: "Show call history on this Mac",
                    icon: "clock.arrow.circlepath",
                    isOn: Binding(
                        get: { settings.showsCallHistory },
                        set: { settings.showsCallHistory = $0 }
                    )
                )

                SettingsToggleView(
                    name: "Make and answer calls on this Mac (Bluetooth)",
                    icon: "phone.fill",
                    isOn: Binding(
                        get: { callControl.isEnabled },
                        set: { callControl.setEnabled($0) }
                    )
                )
                .disabled(!history.pcConsent || !callControl.isOffered)

                if callControl.isEnabled, let notice = callControl.connectionNotice {
                    CallControlNoticeView(notice: notice)
                        .environment(callControl)
                }
            } else {
                Text("Connect your Samsung phone via Phone Link to enable call history and Bluetooth calling.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    // MARK: - Mirroring Card

    @ViewBuilder
    private func mirroringCard(controller: EngineController) -> some View {
        let mirroring = phoneLink.screenMirroring
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Native Phone Link Screen Mirroring", systemImage: "apps.iphone")
                    .font(.headline)
                Spacer()
                Button("Mirror Phone Screen") {
                    phoneLink.mirrorPhoneScreen()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!phoneLink.canMirror)
            }

            if let status = mirroring.status {
                if mirroring.isOffered {
                    let settings = status.settings
                    SettingsToggleView(
                        name: "Open phone screen and apps on this Mac",
                        icon: "rectangle.on.rectangle",
                        isOn: mirrorSettingBinding(\.allowApps)
                    )
                    SettingsToggleView(
                        name: "Turn phone screen black while mirroring",
                        icon: "moon.fill",
                        isOn: mirrorSettingBinding(\.blackScreen)
                    )
                    .disabled(!settings.allowApps)

                    if status.audioSupported {
                        SettingsToggleView(
                            name: "Stream phone audio to this Mac",
                            icon: "speaker.wave.2",
                            isOn: mirrorSettingBinding(\.audioStreaming)
                        )
                        .disabled(!settings.allowApps)
                    }

                    if status.adaptiveLayout {
                        SettingsToggleView(
                            name: "Always open apps in expanded layout",
                            icon: "arrow.up.left.and.arrow.down.right",
                            isOn: mirrorSettingBinding(\.alwaysExpanded)
                        )
                        .disabled(!settings.allowApps)
                    }
                } else {
                    Text("This phone does not report screen mirroring support over Link to Windows.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                Text("Connect your Samsung phone via Phone Link above to configure native screen mirroring.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .glassBoxIfAvailable(radius: 18)
    }

    // MARK: - Helpers

    private func mirrorSettingBinding(_ key: WritableKeyPath<MirrorSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { phoneLink.screenMirroring.status?.settings[keyPath: key] ?? false },
            set: { value in phoneLink.screenMirroring.updateSettings { $0[keyPath: key] = value } }
        )
    }

    private func phaseDescription(_ phase: EngineController.Phase, connected: Bool) -> String {
        switch phase {
        case .idle:
            return "Not connected"
        case .starting:
            return "Connecting to Microsoft Phone Link…"
        case .webSignIn:
            return "Waiting for Microsoft account sign-in"
        case .selectingPhone:
            return "Signed in — choose or pair your Samsung phone"
        case .running:
            if connected {
                return "Connected to \(phoneLink.connectedPhoneName ?? "phone") via Link to Windows"
            } else {
                return "Signed in — waiting for phone session"
            }
        case .failed:
            return "Connection failed"
        case .accountRemoved:
            return "Device removed from Microsoft account"
        case .signedOut:
            return "Signed out"
        }
    }

    private func headerSection(title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.title3.weight(.semibold))
    }
}

/// Hosts Microsoft account sign-in and phone selection in a modal sheet from AirSync Settings.
private struct PhoneLinkSignInSheet: View {
    let controller: EngineController
    let pairing: PairingModel
    let onDismiss: () -> Void
    @AppStorage("didSeeDeviceRegistrationNotice") private var didSeeNotice = false
    @State private var selectedPhoneId: String?
    @State private var pairingShown = false

    var body: some View {
        VStack(spacing: 14) {
            content
        }
        .frame(width: 520, height: 600)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close") { onDismiss() }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch controller.phase {
        case let .webSignIn(signIn):
            if signIn.request.kind == .login && !didSeeNotice {
                VStack(spacing: 16) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 48))
                        .foregroundColor(.accentColor)
                    Text("Connect Samsung Phone Link")
                        .font(.title2.weight(.semibold))
                    Text("Phone Link registers this Mac with your Microsoft account as a Windows device so your Samsung phone can connect and mirror its screen natively without ADB or scrcpy.")
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                    Spacer()
                    HStack {
                        Button("Cancel") {
                            controller.cancelWebSignIn(declined: true)
                            onDismiss()
                        }
                        Button("Continue") { didSeeNotice = true }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(28)
            } else {
                VStack(spacing: 0) {
                    WebSignInWebView(
                        request: signIn.request,
                        onResult: { json in controller.completeWebSignIn(json: json) },
                        onCannotLoad: {
                            if case let .webSignIn(current) = controller.phase, current.requestId == signIn.requestId {
                                controller.cancelWebSignIn(declined: false)
                            }
                        }
                    )
                    .id(signIn.requestId)
                    HStack {
                        Button("Cancel") {
                            controller.cancelWebSignIn(declined: true)
                            onDismiss()
                        }
                        .keyboardShortcut(.cancelAction)
                        Spacer()
                    }
                    .padding(10)
                }
            }
        case .selectingPhone:
            VStack(spacing: 14) {
                Text("Choose Your Samsung Phone")
                    .font(.title2.weight(.semibold))
                    .padding(.top, 20)
                if controller.phones.isEmpty || pairingShown {
                    PairingView(onCancel: controller.phones.isEmpty ? nil : {
                        pairing.cancel()
                        pairingShown = false
                    })
                    .environment(pairing)
                    if controller.phones.isEmpty {
                        Button("Check Again") { controller.reloadPhones() }
                    }
                } else {
                    List(controller.phones, id: \.id, selection: $selectedPhoneId) { phone in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(phone.name)
                            if let model = phone.model, model != phone.name {
                                Text(model)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                    HStack {
                        Button("Pair a New Phone…") { pairingShown = true }
                        Button("Connect") {
                            if let selectedPhoneId {
                                controller.selectPhone(selectedPhoneId)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selectedPhoneId == nil)
                    }
                }
            }
            .padding()
            .onAppear {
                if selectedPhoneId == nil, controller.phones.count == 1 {
                    selectedPhoneId = controller.phones.first?.id
                }
            }
        case let .failed(message):
            VStack(spacing: 14) {
                Text("Couldn't Connect")
                    .font(.title2.weight(.semibold))
                Text(message)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                HStack {
                    Button("Close") { onDismiss() }
                    Button("Try Again") { controller.start() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
        case .idle, .starting, .signedOut, .accountRemoved:
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting to Microsoft Phone Link…")
                    .foregroundColor(.secondary)
                Button("Cancel") { onDismiss() }
            }
            .padding()
        case .running:
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 40))
                    .foregroundColor(.green)
                Text("Connected")
                    .font(.title3.weight(.semibold))
                Button("Done") { onDismiss() }
                    .buttonStyle(.borderedProminent)
            }
            .padding()
        }
    }
}
