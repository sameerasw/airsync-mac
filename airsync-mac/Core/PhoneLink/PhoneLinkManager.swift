import AppKit
import Combine
import Foundation
import PhoneLinkEngine
import PhoneLinkKit
import SwiftUI

/// Bridges Microsoft's Link to Windows (Phone Link) protocol into AirSync for Samsung devices.
/// Manages authentication, device pairing/selection, native Phone Link screen mirroring (non-ADB),
/// and syncing call logs, messages, contacts, photos, notifications, and device status.
@MainActor
final class PhoneLinkManager: ObservableObject {
    static let shared = PhoneLinkManager()

    let hub: EngineEventHub
    let edges: SystemEdges
    let navigator: AppNavigator
    let controller: EngineController
    let screenMirroring: ScreenMirroringModel
    let pairing: PairingModel
    let phoneApps: PhoneAppsModel
    let settings: SettingsModel
    let calls: CallsModel
    let callControl: CallControlModel
    let messages: MessagesModel
    let contacts: ContactsModel
    let photos: PhotosModel
    let notifications: NotificationsModel
    let deviceStatus: DeviceStatusModel
    let mediaControls: MediaControlsModel
    let wallpaper: WallpaperModel

    @Published var lastError: String?
    @Published var autoConnectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoConnectEnabled, forKey: Self.autoConnectKey)
        }
    }

    private var mirrorWindows: MirrorWindows?
    private var activeCallSyncTimer: Timer?

    private static let autoConnectKey = "phoneLinkAutoConnect"
    private static let hasSignedInKey = "phoneLinkHasSignedIn"

    var hasSignedInBefore: Bool {
        get { UserDefaults.standard.bool(forKey: Self.hasSignedInKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.hasSignedInKey) }
    }

    private init() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.sameerasw.airsync"
        try? LogArchive.install(bundleID: bundleID)
        let keychainService = "\(bundleID).phonelink"
        let hub = EngineEventHub()
        let navigator = AppNavigator()
        let edges = SystemEdges.live(keychainService: keychainService)
        let dataDir = Self.dataDirectory(bundleID: bundleID)

        let engine = Engine(
            store: edges.store,
            lock: edges.lock,
            host: edges.host,
            reachability: edges.reachability,
            events: EventBridge(hub: hub),
            notifier: edges.notifier,
            pasteboard: edges.pasteboard,
            imageCodec: edges.imageCodec,
            pcStatus: edges.pcStatus,
            attachmentImaging: edges.attachmentImaging,
            fileTypes: edges.fileTypes,
            proximity: edges.proximity,
            pcPower: edges.pcPower,
            pcWallpaper: edges.pcWallpaper,
            phoneBluetooth: edges.phoneBluetooth,
            hotspotWifi: edges.hotspotWifi,
            phoneCamera: edges.phoneCamera,
            phoneAppsHost: edges.phoneAppsHost,
            mirrorPresenter: edges.mirrorPresenter,
            dataDir: dataDir.path
        )

        let controller = EngineController(engine: engine, hub: hub)
        let phoneApps = PhoneAppsModel(api: controller.phoneApps, hub: hub)
        let pairing = PairingModel(api: controller.pairing, hub: hub)
        let settings = SettingsModel(
            notifications: controller.notifications,
            messaging: controller.messaging,
            contacts: controller.contacts,
            calling: controller.calling,
            photos: controller.photos,
            clipboard: controller.clipboard,
            deviceStatus: controller.deviceStatus,
            phone: controller.phoneApi,
            hub: hub
        )
        let mirroring = ScreenMirroringModel(
            api: controller.screenMirroring,
            hub: hub,
            appName: { package in phoneApps.storedName(of: package) },
            phoneName: { controller.phone?.name }
        )
        let calls = CallsModel(api: controller.calling, hub: hub, navigator: navigator)
        let callControl = CallControlModel(
            api: controller.calling,
            messaging: controller.messaging,
            hub: hub,
            navigator: navigator,
            ringer: CallRinger()
        )
        let messages = MessagesModel(
            api: controller.messaging,
            contacts: controller.contacts,
            hub: hub,
            navigator: navigator
        )
        let contacts = ContactsModel(api: controller.contacts, hub: hub, navigator: navigator)
        let photos = PhotosModel(api: controller.photos, hub: hub)
        let notifications = NotificationsModel(api: controller.notifications, hub: hub, navigator: navigator)
        let deviceStatus = DeviceStatusModel(api: controller.deviceStatus, hub: hub)
        let mediaControls = MediaControlsModel(api: controller.audio, hub: hub)
        let wallpaper = WallpaperModel(api: controller.wallpaper, hub: hub)

        self.hub = hub
        self.edges = edges
        self.navigator = navigator
        self.controller = controller
        self.phoneApps = phoneApps
        self.pairing = pairing
        self.settings = settings
        self.screenMirroring = mirroring
        self.calls = calls
        self.callControl = callControl
        self.messages = messages
        self.contacts = contacts
        self.photos = photos
        self.notifications = notifications
        self.deviceStatus = deviceStatus
        self.mediaControls = mediaControls
        self.wallpaper = wallpaper

        let savedAuto = UserDefaults.standard.object(forKey: Self.autoConnectKey)
        self.autoConnectEnabled = savedAuto == nil ? true : UserDefaults.standard.bool(forKey: Self.autoConnectKey)

        self.mirrorWindows = MirrorWindows(model: mirroring, presenter: edges.mirrorPresenter) { view in
            AnyView(
                view
                    .environment(mirroring)
            )
        }

        mirroring.notifier = edges.notifier
        mirroring.presentFailure = { [weak self] failure in
            self?.lastError = failure.message
        }
        edges.mirrorPresenter.onAudioOutputChanged = { [weak mirroring] in
            mirroring?.audioOutputChanged()
        }
        edges.mirrorPresenter.onPowerSourceChanged = { [weak mirroring] in
            mirroring?.idleInputsChanged()
        }
        phoneApps.launcher = { [weak self] target in
            self?.screenMirroring.launch(target)
        }

        callControl.presentPopup = { [weak self] _ in
            self?.syncActiveCallToAppState()
        }
        callControl.presentCallWindow = { [weak self] _ in
            self?.syncActiveCallToAppState()
        }
        callControl.canMessage = { [weak self] in
            self?.messages.isGated == false
        }
        navigator.presentBluetoothSettings = {
            if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
                NSWorkspace.shared.open(url)
            }
        }

        hub.onStart { [weak self] in
            self?.hasSignedInBefore = true
            if UserDefaults.standard.string(forKey: "mirroringProtocolMode") == nil {
                AppState.shared.mirroringProtocolMode = .samsungPhoneLink
            }
            self?.syncAllToAppState()
            self?.objectWillChange.send()
        }

        hub.onEvent { [weak self] event in
            self?.handleEngineEvent(event)
        }
    }

    // MARK: - Lifecycle

    func startIfNeeded() {
        guard autoConnectEnabled, hasSignedInBefore else { return }
        if controller.phase == .idle {
            controller.start()
        }
    }

    func start() {
        lastError = nil
        controller.start()
    }

    func setForeground(_ active: Bool) {
        controller.setForeground(active)
    }

    func stop() async {
        mirrorWindows?.closeAll()
        await controller.stop()
    }

    func closeAllMirrorWindows() {
        mirrorWindows?.closeAll()
    }

    func signOut() async {
        do {
            try await controller.signOut()
            hasSignedInBefore = false
            lastError = nil
            syncAllToAppState()
        } catch {
            lastError = UserText.describe(error)
        }
    }

    func selectPhone(_ id: String) {
        controller.selectPhone(id)
    }

    func reloadPhones() {
        controller.reloadPhones()
    }

    // MARK: - Mirroring

    var isRunning: Bool {
        controller.phase == .running
    }

    var canMirror: Bool {
        isRunning && screenMirroring.isOffered
    }

    var isConnected: Bool {
        controller.connected
    }

    var connectedPhoneName: String? {
        controller.phone?.name
    }

    var connectedPhoneModel: String? {
        controller.phone?.model
    }

    func mirrorPhoneScreen() {
        guard canMirror else {
            if !isRunning {
                start()
            }
            return
        }
        screenMirroring.openPhoneScreen()
    }

    func mirrorApp(packageName: String) {
        guard canMirror else {
            if !isRunning {
                start()
            }
            return
        }
        screenMirroring.launch(.app(packageName: packageName))
    }

    // MARK: - Sync Phone Link Data into AirSync AppState

    private func handleEngineEvent(_ event: EngineEvent) {
        switch event {
        case .calling:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.syncCallEventsToAppState()
                self?.syncActiveCallToAppState()
            }
        case .notifications:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.syncNotificationsToAppState()
            }
        case .deviceStatus, .audio:
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.syncStatusToAppState()
            }
        case .phoneSession, .phoneChanged, .phoneUnlinked:
            syncAllToAppState()
        default:
            break
        }
        objectWillChange.send()
    }

    func syncAllToAppState() {
        syncCallEventsToAppState()
        syncNotificationsToAppState()
        syncStatusToAppState()
    }

    func syncCallEventsToAppState() {
        guard isRunning else { return }
        let deviceId = controller.phone?.id ?? "phonelink"
        let mapped: [CallEvent] = calls.calls.prefix(50).map { item in
            let direction: CallDirection = (item.kind == .outgoing) ? .outgoing : .incoming
            let state: CallState
            switch item.kind {
            case .missed: state = .missed
            case .rejected, .blocked: state = .rejected
            case .incoming, .outgoing, .answeredExternally: state = .ended
            case .voicemail, .unknown: state = .ended
            }
            return CallEvent(
                eventId: "pl_\(item.callId)",
                contactName: item.name ?? (item.number.isEmpty ? "Private Number" : item.number),
                number: item.number,
                normalizedNumber: item.number,
                direction: direction,
                state: state,
                timestamp: item.startMs,
                deviceId: deviceId,
                contactPhoto: nil
            )
        }
        let nonPhoneLink = AppState.shared.callEvents.filter { !$0.eventId.hasPrefix("pl_") }
        AppState.shared.callEvents = mapped + nonPhoneLink
    }

    func syncNotificationsToAppState() {
        guard isRunning else { return }
        // Only populate AirSync's notification list from Phone Link when WebSocket isn't already providing them,
        // or merge Phone Link notifications with a "pl_" prefix.
        let mapped: [Notification] = notifications.notifications.prefix(50).map { item in
            Notification(
                title: item.title ?? item.appName ?? "Phone Link",
                body: item.body,
                app: item.appName ?? item.packageName,
                nid: "pl_\(item.key)",
                package: item.packageName,
                priority: item.pinned ? "high" : "",
                actions: []
            )
        }
        let nonPhoneLink = AppState.shared.notifications.filter { !$0.nid.hasPrefix("pl_") }
        AppState.shared.notifications = nonPhoneLink + mapped
    }

    func syncStatusToAppState() {
        guard isRunning, AppState.shared.device == nil || AppState.shared.status == nil else {
            return
        }
        var batteryLevel = 0
        var isCharging = false
        if let status = deviceStatus.status,
           case let .level(percent, charging, _) = status.battery {
            batteryLevel = Int(percent)
            isCharging = charging
        }
        var musicInfo: DeviceStatus.Music? = nil
        if let session = mediaControls.sessions.first {
            musicInfo = DeviceStatus.Music(
                isPlaying: session.playing,
                title: session.title ?? "",
                artist: session.artist ?? "",
                volume: 50,
                isMuted: false,
                albumArt: "",
                likeStatus: "none",
                duration: 0,
                position: 0,
                isBuffering: false
            )
        }
        AppState.shared.status = DeviceStatus(
            battery: DeviceStatus.Battery(level: batteryLevel, isCharging: isCharging),
            isPaired: true,
            music: musicInfo
        )
    }

    // MARK: - AirSync Native Call Window Sync

    func syncActiveCallToAppState() {
        guard let active = callControl.calls.first else {
            activeCallSyncTimer?.invalidate()
            activeCallSyncTimer = nil
            if AppState.shared.activeCall?.eventId.hasPrefix("pl_call_") == true {
                AppState.shared.activeCall = nil
            }
            return
        }

        let direction: CallDirection = active.incoming ? .incoming : .outgoing
        let state: CallState
        switch active.status {
        case .incoming:
            state = .ringing
        case .dialing:
            state = .offhook
        case .talking, .held:
            state = .accepted
        }

        let mapped = CallEvent(
            eventId: "pl_call_\(active.id)",
            contactName: active.name ?? (active.number.isEmpty ? "Unknown" : active.number),
            number: active.number,
            normalizedNumber: active.number,
            direction: direction,
            state: state,
            timestamp: Int64(Date().timeIntervalSince1970 * 1000),
            deviceId: controller.phone?.id ?? "phonelink",
            contactPhoto: nil
        )
        AppState.shared.activeCall = mapped
        AppState.shared.lastCallProgressReceived = Date()

        if activeCallSyncTimer == nil {
            activeCallSyncTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    if self.callControl.calls.isEmpty {
                        self.activeCallSyncTimer?.invalidate()
                        self.activeCallSyncTimer = nil
                    } else if AppState.shared.activeCall?.eventId.hasPrefix("pl_call_") == true {
                        AppState.shared.lastCallProgressReceived = Date()
                    }
                }
            }
        }
    }

    func handleCallActionFromAirSync(_ eventId: String, action: String) {
        let idStr = eventId.replacingOccurrences(of: "pl_call_", with: "")
        guard let callId = UInt64(idStr),
              let call = callControl.calls.first(where: { $0.id == callId }) ?? callControl.calls.first else {
            return
        }
        Task {
            switch action {
            case "accept":
                await callControl.answer(call)
            case "decline":
                await callControl.decline(call)
            case "end":
                await callControl.end(call)
            default:
                break
            }
        }
    }

    // MARK: - Helpers

    private static func dataDirectory(bundleID: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("AirSync/PhoneLink/\(bundleID)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
