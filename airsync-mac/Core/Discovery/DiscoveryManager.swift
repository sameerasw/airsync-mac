import Foundation
import Combine
import Network
import SystemConfiguration

class DiscoveryManager: ObservableObject {
    static let shared = DiscoveryManager()
    
    @Published var discoveredDevices: [DiscoveredDevice] = []
    
    private let bonjourAdvertiser = BonjourServiceAdvertiser()
    private let bonjourBrowser = BonjourServiceBrowser()
    private let udpDiscovery = UdpBroadcastDiscovery()
    
    private var mdnsDevices: [String: DiscoveredDevice] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var isRunning = false
    private var networkMonitor: NWPathMonitor?
    private var reachabilityTimer: Timer?
    
    private init() {
        setupBonjourBrowser()
        setupUdpDiscoveryObserver()
        setupNetworkMonitor()
        DispatchQueue.main.async { [weak self] in
            self?.setupDeviceConnectionObserver()
        }
    }
    
    @Published var availableWifiDeviceForCurrentBLE: DiscoveredDevice? = nil
    private var wifiAutoSwitchTimer: Timer?
    private var wifiStabilityDisconnectBleTimer: Timer?
    private var lastDeviceReconnectAttemptAt: Date?
    private static let lastDeviceReconnectCooldown: TimeInterval = 15.0

    private func setupDeviceConnectionObserver() {
        AppState.shared.$device
            .receive(on: DispatchQueue.main)
            .sink { [weak self] device in
                guard let self = self else { return }
                if let device = device {
                    let isBLE = device.isBLE
                    if !isBLE {
                        if self.isRunning {
                            print("[DiscoveryManager] Wi-Fi device connected. Stopping discovery and advertising.")
                            self.stop()
                        }
                        // If auto-switch is enabled and BLE is active, wait 5s to ensure Wi-Fi is stable before disconnecting BLE
                        if AppState.shared.isAutoSwitchWithBLEEnabled && BLECentralManager.shared.isAuthenticated {
                            print("[DiscoveryManager] Connected to Wi-Fi while BLE is active. Starting 5s stability timer before disconnecting BLE...")
                            self.wifiStabilityDisconnectBleTimer?.invalidate()
                            self.wifiStabilityDisconnectBleTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { _ in
                                if AppState.shared.device?.isRegularConnection == true && BLECentralManager.shared.isAuthenticated {
                                    print("[DiscoveryManager] Wi-Fi connection stayed stable for 5s! Disconnecting BLE connection...")
                                    BLECentralManager.shared.disconnect()
                                }
                            }
                        }
                    } else {
                        self.wifiStabilityDisconnectBleTimer?.invalidate()
                        self.wifiStabilityDisconnectBleTimer = nil
                        if !self.isRunning {
                            print("[DiscoveryManager] BLE device connected. Keeping discovery active for Wi-Fi switch.")
                            self.start()
                        }
                    }
                } else {
                    self.wifiStabilityDisconnectBleTimer?.invalidate()
                    self.wifiStabilityDisconnectBleTimer = nil
                    if !self.isRunning {
                        print("[DiscoveryManager] No device connected. Resuming discovery and advertising.")
                        self.start()
                    }
                }
                self.updateAvailableWifiDevice()
            }
            .store(in: &cancellables)
    }
    
    func updateAvailableWifiDevice() {
        guard let detected = evaluateAvailableWifiDeviceForCurrentBLE(),
              let bestIP = detected.ips.first(where: { $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty }) else {
            self.availableWifiDeviceForCurrentBLE = nil
            if wifiAutoSwitchTimer != nil {
                wifiAutoSwitchTimer?.invalidate()
                wifiAutoSwitchTimer = nil
            }
            return
        }

        // Verify TCP reachability over Wi-Fi socket before exposing to UI or auto-switching
        verifyIPReachability(ip: bestIP, port: Self.reachablePort(detected)) { [weak self] isReachable in
            guard let self = self else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard isReachable else {
                    print("[DiscoveryManager] Discovered Wi-Fi device (\(detected.name)) is NOT reachable over TCP at \(bestIP):\(detected.port). Ignoring stale mDNS record.")
                    self.availableWifiDeviceForCurrentBLE = nil
                    if self.wifiAutoSwitchTimer != nil {
                        self.wifiAutoSwitchTimer?.invalidate()
                        self.wifiAutoSwitchTimer = nil
                    }
                    return
                }

                self.availableWifiDeviceForCurrentBLE = detected

                if AppState.shared.isAutoSwitchWithBLEEnabled {
                    if self.wifiAutoSwitchTimer == nil {
                        print("[DiscoveryManager] Auto-switch enabled: Verified Wi-Fi endpoint (\(detected.name) at \(bestIP)). Starting 5s stability timer...")
                        self.wifiAutoSwitchTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                            guard let self = self else { return }
                            self.wifiAutoSwitchTimer = nil
                            
                            guard let targetDevice = self.evaluateAvailableWifiDeviceForCurrentBLE(),
                                  let targetIP = targetDevice.ips.first(where: { $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty }) else {
                                print("[DiscoveryManager] Wi-Fi device lost before 5s auto-switch. Cancelling switch.")
                                return
                            }

                            self.verifyIPReachability(ip: targetIP, port: Self.reachablePort(targetDevice)) { isStillReachable in
                                guard isStillReachable else {
                                    print("[DiscoveryManager] Wi-Fi device socket closed before auto-switch. Cancelling switch.")
                                    return
                                }
                                print("[DiscoveryManager] Wi-Fi device verified reachable for 5s! Triggering auto-switch to Wi-Fi...")
                                QuickConnectManager.shared.connect(to: targetDevice)
                            }
                        }
                    }
                } else {
                    if self.wifiAutoSwitchTimer != nil {
                        self.wifiAutoSwitchTimer?.invalidate()
                        self.wifiAutoSwitchTimer = nil
                    }
                }
            }
        }
    }
    
    private func evaluateAvailableWifiDeviceForCurrentBLE() -> DiscoveredDevice? {
        let isBLEConnected = BLECentralManager.shared.isAuthenticated ||
            (AppState.shared.device?.isBLE == true)
            
        guard isBLEConnected else { return nil }
        
        let currentName = AppState.shared.device?.name ?? BLECentralManager.shared.connectedDeviceName ?? ""
        let currentId = AppState.shared.device?.deviceId ?? ""
        
        return discoveredDevices.first { discovered in
            let wifiIps = discovered.ips.filter { $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty }
            guard !wifiIps.isEmpty else { return false }
            
            if !currentId.isEmpty && !discovered.deviceId.isEmpty && currentId == discovered.deviceId {
                return true
            }
            
            if !currentName.isEmpty {
                let clean1 = cleanName(currentName)
                let clean2 = cleanName(discovered.name)
                if !clean1.isEmpty && !clean2.isEmpty && (clean1 == clean2 || clean1.contains(clean2) || clean2.contains(clean1)) {
                    return true
                }
            }
            
            return false
        }
    }
    
    private func cleanName(_ name: String) -> String {
        return name
            .replacingOccurrences(of: "AirSync-", with: "")
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
    
    func start() {
        guard !isRunning else { return }
        if AppState.shared.connectionMode == .nearby {
            print("[Discovery] Connection mode is Nearby only. Skipping DiscoveryManager start.")
            return
        }
        isRunning = true
        
        print("[Discovery] Starting DiscoveryManager")
        bonjourAdvertiser.start()
        bonjourBrowser.start()
        udpDiscovery.start()
        startReachabilityTimer()
    }
    
    func stop() {
        guard isRunning else { return }
        isRunning = false
        
        print("[Discovery] Stopping DiscoveryManager")
        bonjourAdvertiser.stop()
        bonjourBrowser.stop()
        udpDiscovery.stop()
        stopReachabilityTimer()
        
        mdnsDevices.removeAll()
        discoveredDevices.removeAll()
    }
    
    func broadcastBurst() {
        udpDiscovery.broadcastBurst()
    }
    
    private func setupBonjourBrowser() {
        bonjourBrowser.onDeviceDiscovered = { [weak self] device in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.mdnsDevices[device.deviceId] = device
                self.mergeAndPublish()
            }
        }
        
        bonjourBrowser.onDeviceLost = { [weak self] deviceId in
            guard let self = self else { return }
            DispatchQueue.main.async {
                self.mdnsDevices.removeValue(forKey: deviceId)
                self.mergeAndPublish()
            }
        }
    }
    
    private func setupUdpDiscoveryObserver() {
        udpDiscovery.$discoveredDevices
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.mergeAndPublish()
            }
            .store(in: &cancellables)
    }
    
    private func mergeAndPublish() {
        var merged: [String: DiscoveredDevice] = [:]
        
        for device in udpDiscovery.discoveredDevices {
            let filteredIps = device.ips.filter { isIPOnLocalNetwork($0) }
            if !filteredIps.isEmpty {
                var d = device
                d.ips = filteredIps
                merged[device.deviceId] = d
            }
        }
        
        for (_, device) in mdnsDevices {
            let filteredIps = device.ips.filter { isIPOnLocalNetwork($0) }
            guard !filteredIps.isEmpty else { continue }
            
            var d = device
            d.ips = filteredIps
            
            if let existing = merged[device.deviceId] {
                let mergedIps = existing.ips.union(d.ips)
                let mergedDevice = DiscoveredDevice(
                    deviceId: device.deviceId,
                    name: device.name,
                    ips: mergedIps,
                    port: device.port,
                    type: device.type,
                    lastSeen: max(existing.lastSeen, device.lastSeen),
                    discoverySource: .mdns
                )
                merged[device.deviceId] = mergedDevice
            } else {
                merged[device.deviceId] = d
            }
        }
        
        self.discoveredDevices = Array(merged.values)
        self.updateAvailableWifiDevice()
        self.attemptAutoReconnectToLastDevice()
    }

    private var reconnectCheckInFlight = false

    /// The port to check a discovered phone on. Its UDP presence carries no port (it arrives as 0, so the check always
    /// failed and a phone found only over UDP was never reconnected); its wake-up server listens on 8888.
    private static func reachablePort(_ device: DiscoveredDevice) -> Int {
        device.port > 0 ? device.port : 8888
    }

    private func attemptAutoReconnectToLastDevice() {
        guard AppState.shared.device == nil else { return }
        guard !UserDefaults.standard.isManuallyDisconnected else { return }

        // Any phone this Mac has been connected to, this network's first: a network new to the Mac has no record
        let known = QuickConnectManager.shared.knownPhones()
        guard !known.isEmpty else { return }

        guard let candidate = known.lazy.compactMap({ lastDevice in self.discoveredDevices.first(where: { discovered in
            let wifiIps = discovered.ips.filter { $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty }
            guard !wifiIps.isEmpty else { return false }

            if !lastDevice.deviceId.isEmpty && !discovered.deviceId.isEmpty {
                return lastDevice.deviceId == discovered.deviceId
            }

            let clean1 = self.cleanName(lastDevice.name)
            let clean2 = self.cleanName(discovered.name)
            return !clean1.isEmpty && !clean2.isEmpty && clean1 == clean2
        }) }).first, let bestIP = candidate.ips.first(where: { $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty }) else { return }

        if let lastAttempt = lastDeviceReconnectAttemptAt,
           Date().timeIntervalSince(lastAttempt) < Self.lastDeviceReconnectCooldown {
            return
        }

        // One check at a time: discovery updates and the 10 s timer both call this, and two checks in flight both
        // passed the cooldown and woke the phone twice
        guard !reconnectCheckInFlight else { return }
        reconnectCheckInFlight = true
        verifyIPReachability(ip: bestIP, port: Self.reachablePort(candidate)) { [weak self] isReachable in
            DispatchQueue.main.async { self?.reconnectCheckInFlight = false }
            guard let self = self, isReachable else { return }
            DispatchQueue.main.async {
                guard AppState.shared.device == nil, !UserDefaults.standard.isManuallyDisconnected else { return }
                print("[DiscoveryManager] Last connected device '\(candidate.name)' reappeared on the network. Auto-reconnecting...")
                self.lastDeviceReconnectAttemptAt = Date()
                QuickConnectManager.shared.connect(to: candidate)
            }
        }
    }
    
    // MARK: - The phone's own hotspot

    /// On the phone's own hotspot the phone is the network's router and Android does not announce AirSync there over
    /// Bonjour. Its wake-up server is recognised by its answer to a plain GET (405 with this message); then it is woken
    /// like a discovered phone. A router that is not the phone never gets a wake-up.
    private static let routerProbeCooldown: TimeInterval = 20
    private static let routerProbeCooldownMax: TimeInterval = 120
    private static let wakeServerSignature = "Method not allowed or path not found"
    private var routerProbeAt: Date?
    /// Grows while the router keeps not being the phone (20, 40, 80, 120 s); a network change starts it over.
    private var routerProbeMisses = 0
    private var routerProbeNote = ""

    /// One log line per change of outcome, not per probe.
    private func noteRouterProbe(_ note: String) {
        guard note != routerProbeNote else { return }
        routerProbeNote = note
        print("[DiscoveryManager] Hotspot check: \(note)")
    }

    func wakePhoneIfItIsTheRouter(force: Bool = false) {
        guard AppState.shared.device == nil else { noteRouterProbe("a phone is connected"); return }
        guard !UserDefaults.standard.isManuallyDisconnected else { noteRouterProbe("disconnected by hand: not waking"); return }
        guard QuickConnectManager.shared.connectingDeviceID == nil else { return }
        // Found on this network the usual way (Bonjour, UDP): the usual reconnect handles it, and ordinary routers are
        // not probed. Not an address from elsewhere, e.g. the phone's mobile-data IP seen over Bluetooth.
        let localIP = discoveredDevices.lazy.flatMap { $0.ips }.first {
            $0 != "Bluetooth LE" && $0 != "Nearby" && !$0.isEmpty && isIPOnLocalNetwork($0) }
        if let localIP = localIP { noteRouterProbe("a phone is discovered on this network (\(localIP))"); return }
        if force { routerProbeMisses = 0 }
        let cooldown = min(Self.routerProbeCooldown * pow(2, Double(min(routerProbeMisses, 3))), Self.routerProbeCooldownMax)
        if !force, let last = routerProbeAt, Date().timeIntervalSince(last) < cooldown { return }
        guard let router = Self.primaryRouter() else { noteRouterProbe("no Wi-Fi or Ethernet router"); return }
        guard let known = QuickConnectManager.shared.knownPhones().first else {
            noteRouterProbe("no paired phone known"); return
        }
        routerProbeAt = Date()
        guard let url = URL(string: "http://\(router):8888/") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        // Its own session, connection closed after: the wake-up POST that follows must not reuse it (it failed with
        // "The network connection was lost", -1005).
        request.setValue("close", forHTTPHeaderField: "Connection")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        session.dataTask(with: request) { [weak self] data, response, error in
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard code == 405, let data = data, String(decoding: data, as: UTF8.self).contains(Self.wakeServerSignature) else {
                DispatchQueue.main.async {
                    self?.routerProbeMisses += 1
                    self?.noteRouterProbe("router \(router) is not an AirSync phone (HTTP \(code)\(error.map { ", \($0.localizedDescription)" } ?? ""))")
                }
                return
            }
            DispatchQueue.main.async {
                guard let self = self, AppState.shared.device == nil, !UserDefaults.standard.isManuallyDisconnected else { return }
                self.routerProbeMisses = 0
                self.noteRouterProbe("router \(router) is the phone")
                print("[DiscoveryManager] The network's router \(router) is an AirSync phone (its hotspot): waking it")
                QuickConnectManager.shared.connect(to: DiscoveredDevice(
                    deviceId: known.deviceId, name: known.name, ips: [router], port: 8888,
                    type: "android", lastSeen: Date(), discoverySource: .udp))
            }
        }.resume()
    }

    /// IPv4 router of the primary network service, if that is Wi-Fi or Ethernet (not a VPN tunnel).
    private static func primaryRouter() -> String? {
        guard let global = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let router = global["Router"] as? String,
              let iface = global["PrimaryInterface"] as? String, iface.hasPrefix("en") else { return nil }
        return router
    }

    func isIPOnLocalNetwork(_ targetIP: String) -> Bool {
        if targetIP == "Bluetooth LE" || targetIP == "Nearby" {
            return true
        }
        
        let adapters = WebSocketServer.shared.getAvailableNetworkAdapters()
        guard !adapters.isEmpty else { return false }
        
        for adapter in adapters {
            if areOnSameSubnet(targetIP, adapter.address) {
                return true
            }
        }
        return false
    }
    
    private func areOnSameSubnet(_ ip1: String, _ ip2: String) -> Bool {
        let p1 = ip1.split(separator: ".")
        let p2 = ip2.split(separator: ".")
        guard p1.count == 4 && p2.count == 4 else { return false }
        
        if ip1.hasPrefix("100.") && ip2.hasPrefix("100.") {
            return true
        }
        if ip1.hasPrefix("192.168.") && ip2.hasPrefix("192.168.") {
            return p1[0] == p2[0] && p1[1] == p2[1] && p1[2] == p2[2]
        }
        return p1[0] == p2[0] && p1[1] == p2[1]
    }
    
    private func setupNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            guard self.isRunning else { return }
            print("[DiscoveryManager] Network path update: \(path.status)")
            
            DispatchQueue.main.async {
                // Clear out stale network devices on network change/disconnect
                self.mdnsDevices.removeAll()
                self.udpDiscovery.discoveredDevices.removeAll()
                self.mergeAndPublish()
                
                // Restart Bonjour browser to trigger fresh searches on the new interface
                self.bonjourBrowser.stop()
                self.bonjourBrowser.start()
            }
            // A new network may be the phone's own hotspot: look once DHCP has settled
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { self.wakePhoneIfItIsTheRouter(force: true) }
        }
        self.networkMonitor = monitor
        monitor.start(queue: DispatchQueue(label: "com.airsync.discoveryManager.network"))
    }
    
    private func startReachabilityTimer() {
        DispatchQueue.main.async { [weak self] in
            self?.reachabilityTimer?.invalidate()
            self?.reachabilityTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
                self?.checkMdnsDevicesReachability()
                self?.attemptAutoReconnectToLastDevice()
                self?.wakePhoneIfItIsTheRouter()
            }
        }
    }
    
    private func stopReachabilityTimer() {
        DispatchQueue.main.async {
            self.reachabilityTimer?.invalidate()
            self.reachabilityTimer = nil
        }
    }
    
    private func checkMdnsDevicesReachability() {
        let devices = mdnsDevices.values
        if devices.isEmpty { return }
        
        for device in devices {
            let ips = device.ips
            let port = device.port
            let deviceId = device.deviceId
            let name = device.name
            
            var checkedCount = 0
            var reachable = false
            let total = ips.count
            
            if total == 0 {
                DispatchQueue.main.async {
                    self.mdnsDevices.removeValue(forKey: deviceId)
                    self.mergeAndPublish()
                }
                continue
            }
            
            for ip in ips {
                verifyIPReachability(ip: ip, port: port) { [weak self] isReachable in
                    guard let self = self else { return }
                    checkedCount += 1
                    if isReachable {
                        reachable = true
                    }
                    
                    if checkedCount == total {
                        if !reachable {
                            print("[Discovery] Device \(name) (\(deviceId)) is not reachable on any IP. Removing device.")
                            DispatchQueue.main.async {
                                self.mdnsDevices.removeValue(forKey: deviceId)
                                self.mergeAndPublish()
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func verifyIPReachability(ip: String, port: Int, completion: @escaping (Bool) -> Void) {
        if ip == "Bluetooth LE" || ip == "Nearby" {
            completion(true)
            return
        }
        
        let host = NWEndpoint.Host(ip)
        let endpointPort = NWEndpoint.Port(integerLiteral: UInt16(port))
        let connection = NWConnection(host: host, port: endpointPort, using: .tcp)
        var completed = false
        
        connection.stateUpdateHandler = { state in
            guard !completed else { return }
            switch state {
            case .ready:
                completed = true
                connection.cancel()
                completion(true)
            case .failed, .cancelled:
                completed = true
                completion(false)
            case .waiting(_):
                break
            default:
                break
            }
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if !completed {
                completed = true
                connection.cancel()
                completion(false)
            }
        }
        
        connection.start(queue: DispatchQueue.global(qos: .utility))
    }
}
