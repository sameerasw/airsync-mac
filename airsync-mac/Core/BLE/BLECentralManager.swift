import AppKit
import Foundation
import CoreBluetooth
import Combine
import CryptoKit

class BLECentralManager: NSObject, ObservableObject {
    static let shared = BLECentralManager()
    
    private var centralManager: CBCentralManager!
    private var discoveredPeripheral: CBPeripheral?
    
    private var characteristics: [CBUUID: CBCharacteristic] = [:]
    private var chunkBuffers: [CBUUID: [Int: Data]] = [:]
    private var discoveredServices: Set<CBUUID> = []
    private var requestedServices: Set<CBUUID> = []
    private var hasAttemptedAuth = false
    private var pendingClientNonce: Data?
    private var pendingServerNonce: Data?
    private var pendingVersion = BLEAuthPolicy.plainVersion
    private var cipher: BLECipher?
    private var frameBuffers: [CBUUID: BLEFrameReassembler] = [:]
    private let sendLock = NSLock()
    private var heartbeatTimer: Timer?
    static let heartbeatInterval: TimeInterval = 15
    static let authTimeout: TimeInterval = 10
    private var failedLinks = 0
    private var authTimer: Timer?
    private var linkRecovery = BLELinkRecovery()
    private var staleTimer: Timer?
    static let watchdogTimeout: TimeInterval = 45
    private let expectedServiceCount = 4
    
    @Published var connectionStatus: BLEConnectionStatus = .disconnected
    @Published var connectedDeviceName: String? = nil
    struct BLEDiscoveryRecord {
        let peripheral: CBPeripheral
        var lastSeen: Date
    }
    
    @Published var discoveredPeripherals: [String: BLEDiscoveryRecord] = [:]
    @Published var connectingDeviceUUID: String? = nil
    
    var isManuallyDisconnected = false
    
    var isConnected: Bool {
        connectionStatus != .disconnected && connectionStatus != .scanning
    }

    var isAuthenticated: Bool {
        connectionStatus == .authenticated
    }

    var isSealed: Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        return cipher != nil && isAuthenticated
    }

    func sendClockProbe() {
        guard TimingLog.shared.enabled, isSealed else { return }
        let t1 = Int64(Date().timeIntervalSince1970 * 1000)
        write(characteristicUUID: BLEConstants.charMediaControl, data: Data(ClockProbe.request(t1: t1).utf8))
    }
    
    enum BLEConnectionStatus: Equatable {
        case disconnected
        case scanning
        case connected
        case authenticated
    }
    
    private var cancellables = Set<AnyCancellable>()
    private var scanTimer: Timer?
    private var connectionTimer: Timer?
    private var watchdogTimer: Timer?
    private var wifiStabilityTimer: Timer?
    
    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
        DispatchQueue.main.async { [weak self] in
            self?.setupWifiStabilityObserver()
        }
    }
    
    private func setupWifiStabilityObserver() {
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.failedLinks = 0 }
            .store(in: &cancellables)

        AppState.shared.$device
            .receive(on: DispatchQueue.main)
            .sink { [weak self] device in
                guard let self = self else { return }
                let isWifiConnected = device != nil && device?.ipAddress != "BLE" && device?.ipAddress != "Bluetooth LE"
                
                if isWifiConnected {
                    if self.isConnected && self.wifiStabilityTimer == nil {
                        print("[BLE] Wi-Fi device connected (\(device?.name ?? "")). Starting 5s stability timer before disconnecting BLE...")
                        self.wifiStabilityTimer?.invalidate()
                        self.wifiStabilityTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: false) { [weak self] _ in
                            guard let self = self else { return }
                            self.wifiStabilityTimer = nil
                            let currentDevice = AppState.shared.device
                            let isStillWifiConnected = currentDevice != nil && currentDevice?.ipAddress != "BLE" && currentDevice?.ipAddress != "Bluetooth LE"
                            if isStillWifiConnected && self.isConnected {
                                print("[BLE] Wi-Fi connection is stable after 5s. Disconnecting redundant BLE connection.")
                                self.disconnect()
                            } else {
                                print("[BLE] Wi-Fi connection was lost before 5s stability check. Keeping BLE active.")
                            }
                        }
                    }
                } else {
                    if self.wifiStabilityTimer != nil {
                        print("[BLE] Wi-Fi disconnected during stability timer. Cancelling BLE disconnect.")
                        self.wifiStabilityTimer?.invalidate()
                        self.wifiStabilityTimer = nil
                    }
                }
            }
            .store(in: &cancellables)
    }
    
    func startScanning() {
        guard centralManager.state == .poweredOn else { return }
        
        let isRegularConnection = AppState.shared.device?.ipAddress != nil && AppState.shared.device?.ipAddress != "BLE" && AppState.shared.device?.ipAddress != "Bluetooth LE"
        guard !isRegularConnection else {
            print("[BLE] Skip scan: Regular connection is active.")
            return
        }
        
        print("[BLE] Starting scan...")
        connectionStatus = .scanning
        
        centralManager.stopScan()
        scanTimer?.invalidate()
        scanTimer = nil
        
        centralManager.scanForPeripherals(withServices: [BLEConstants.serviceSystem], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        
        // Restart scan periodically to avoid stale states
        scanTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                // Skip restart cycle when already connected — nothing to rediscover
                guard self.connectionStatus == .scanning else { return }

                // Prune stale devices older than 25 seconds
                let now = Date()
                let staleUUIDs = self.discoveredPeripherals.filter { now.timeIntervalSince($1.lastSeen) > 15.0 }.map { $0.key }
                for uuid in staleUUIDs {
                    self.discoveredPeripherals.removeValue(forKey: uuid)
                }

                self.centralManager.stopScan()
                self.centralManager.scanForPeripherals(withServices: [BLEConstants.serviceSystem], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        }
    }
    
    func stopScanning() {
        scanTimer?.invalidate()
        scanTimer = nil
        centralManager.stopScan()
        if connectionStatus == .scanning {
            connectionStatus = .disconnected
        }
    }
    
    func disconnect() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        isManuallyDisconnected = true
        pendingClientNonce = nil
        pendingServerNonce = nil
        clearSession()
        
        if let peripheral = discoveredPeripheral {
            peripheral.delegate = nil
            centralManager.cancelPeripheralConnection(peripheral)
        }
        connectionStatus = .disconnected
        connectingDeviceUUID = nil
        discoveredPeripherals.removeAll()
        
        DispatchQueue.main.async {
            if AppState.shared.device?.ipAddress == "Bluetooth LE" || AppState.shared.device?.ipAddress == "BLE" {
                AppState.shared.device = nil
            }
        }
        
        // Resume scanning to immediately show nearby devices in the unpaired list
        if AppState.shared.isBLEEnabled {
            startScanning()
        }
    }
    
    func write(characteristicUUID: CBUUID, data: Data) {
        resetWatchdog()
        guard let peripheral = discoveredPeripheral, let char = characteristics[characteristicUUID] else { return }
        let writeType: CBCharacteristicWriteType = char.properties.contains(.write) ? .withResponse : .withoutResponse
        sendLock.lock()
        defer { sendLock.unlock() }
        guard let cipher, characteristicUUID != BLEConstants.charAuthToken else {
            peripheral.writeValue(data, for: char, type: writeType)
            return
        }
        guard let frame = cipher.seal(data, characteristic: characteristicUUID.uuidString) else { return }
        if characteristicUUID == BLEConstants.charClipboardDataWrite {
            TimingLog.shared.sent(type: "clipboard", transport: "ble", envelopeId: nil, size: data.count, bleKey: "\(cipher.traceLabel):\(BLECipher.seq(of: frame))")
        }
        let maxLength = peripheral.maximumWriteValueLength(for: .withoutResponse)
        for chunk in BLEFrameReassembler.split(frame, maxValueLength: maxLength) {
            peripheral.writeValue(chunk, for: char, type: writeType)
        }
    }

    func writeChunked(characteristicUUID: CBUUID, payload: String) {
        if cipher != nil {
            write(characteristicUUID: characteristicUUID, data: Data(payload.utf8))
            return
        }
        let mtu = discoveredPeripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 20
        let chunks = BLEChunkUtil.splitIntoChunks(payload: payload, mtu: mtu)
        for chunk in chunks {
            write(characteristicUUID: characteristicUUID, data: chunk)
        }
    }
    
    var discoveredBLEDevices: [DiscoveredDevice] {
        let token = SecretValue.read("bleAuthToken") ?? ""
        if token.isEmpty {
            return []
        }
        
        let preferredName = AppState.getPreferredDeviceName(fallback: nil)
        return discoveredPeripherals.values.map { record in
            DiscoveredDevice(
                deviceId: record.peripheral.identifier.uuidString,
                name: preferredName.isEmpty ? (record.peripheral.name ?? "Android Device") : preferredName,
                ips: ["Bluetooth LE"],
                port: 0,
                type: "ble",
                lastSeen: record.lastSeen
            )
        }
    }
    
    func connectManually(toUuid uuidStr: String) {
        let token = SecretValue.read("bleAuthToken") ?? ""
        if token.isEmpty {
            print("[BLE] Cannot connect manually: Devices have never been paired via QR/Wi-Fi before.")
            return
        }
        
        guard connectionStatus == .disconnected || connectionStatus == .scanning else {
            print("[BLE] Already connecting or connected (status: \(connectionStatus))")
            return
        }
        
        guard let record = discoveredPeripherals[uuidStr] else { return }
        let peripheral = record.peripheral
        print("[BLE] Manual connection requested for \(peripheral.name ?? "Unknown")")
        
        isManuallyDisconnected = false
        discoveredPeripheral = peripheral
        centralManager.stopScan()
        scanTimer?.invalidate()
        scanTimer = nil
        
        connectingDeviceUUID = uuidStr
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
        
        connectionTimer?.invalidate()
        connectionTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            print("[BLE] Manual connection timed out, cancelling...")
            if let p = self.discoveredPeripheral {
                p.delegate = nil
                self.centralManager.cancelPeripheralConnection(p)
            }
            self.discoveredPeripheral = nil
            self.connectingDeviceUUID = nil
            self.connectionStatus = .disconnected
            self.characteristics.removeAll()
            self.discoveredServices.removeAll()
            self.hasAttemptedAuth = false
            self.clearSession()
        }
    }
    
    private func clearSession() {
        sendLock.lock()
        cipher = nil
        sendLock.unlock()
        frameBuffers.removeAll()
        let timer = heartbeatTimer
        heartbeatTimer = nil
        DispatchQueue.main.async { timer?.invalidate() }
    }

    private func startHeartbeat() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heartbeatTimer?.invalidate()
            self.heartbeatTimer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
                guard let self, self.isAuthenticated else { return }
                WebSocketServer.shared.sendMacBatteryOverBLE()
            }
        }
    }

    private func resetWatchdog() {
        DispatchQueue.main.async { [weak self] in
            self?.watchdogTimer?.invalidate()
            self?.watchdogTimer = Timer.scheduledTimer(withTimeInterval: Self.watchdogTimeout, repeats: false) { [weak self] _ in
                print("[BLE] Heartbeat timeout (\(Int(Self.watchdogTimeout))s), disconnecting...")
                self?.disconnect()
            }
        }
    }
}

extension BLECentralManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            failedLinks = 0
            if AppState.shared.isBLEEnabled {
                print("[BLE] Bluetooth powered on, starting scan")
                startScanning()
            }
        } else {
            print("[BLE] Bluetooth state changed: \(central.state.rawValue)")
            watchdogTimer?.invalidate()
            watchdogTimer = nil
            connectionTimer?.invalidate()
            connectionTimer = nil
            scanTimer?.invalidate()
            scanTimer = nil
            pendingClientNonce = nil
            pendingServerNonce = nil
            discoveredPeripheral?.delegate = nil
            discoveredPeripheral = nil
            connectingDeviceUUID = nil
            connectedDeviceName = nil
            characteristics.removeAll()
            chunkBuffers.removeAll()
            discoveredServices.removeAll()
            requestedServices.removeAll()
            hasAttemptedAuth = false
            clearSession()
            connectionStatus = .disconnected
            DispatchQueue.main.async {
                if AppState.shared.device?.isBLE == true {
                    AppState.shared.device = nil
                }
            }
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "Unknown"
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let uuidStr = peripheral.identifier.uuidString
        let isNewDevice = discoveredPeripherals[uuidStr] == nil
        if isNewDevice {
            print("[BLE] Discovered \(name) with RSSI: \(RSSI), Services: \(serviceUUIDs.map { $0.uuidString }.joined(separator: ", "))")
        }
        
        DispatchQueue.main.async {
            self.discoveredPeripherals[uuidStr] = BLEDiscoveryRecord(peripheral: peripheral, lastSeen: Date())
        }
        
        // Auto connect if enabled and not manually disconnected
        if AppState.shared.isBLEAutoConnectEnabled && !isManuallyDisconnected {
            guard connectionStatus == .disconnected || connectionStatus == .scanning else { return }
            guard discoveredPeripheral == nil else { return }

            let isWifiConnected = AppState.shared.device != nil && AppState.shared.device?.ipAddress != "BLE" && AppState.shared.device?.ipAddress != "Bluetooth LE"
            if isWifiConnected {
                print("[BLE] Regular Wi-Fi connection is active — skipping auto-connect to BLE")
                return
            }
            
            let token = SecretValue.read("bleAuthToken") ?? ""
            if token.isEmpty {
                return
            }
            
            discoveredPeripheral = peripheral
            centralManager.stopScan()
            scanTimer?.invalidate()
            scanTimer = nil
            
            print("[BLE] Attempting auto-connect to \(name)...")
            centralManager.connect(peripheral, options: [
                CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
            ])
            
            // CoreBluetooth connect() has no timeout — it can hang forever with stale pairing data.
            connectionTimer?.invalidate()
            connectionTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                print("[BLE] Connection timed out, cancelling and retrying...")
                if let p = self.discoveredPeripheral {
                    p.delegate = nil
                    self.centralManager.cancelPeripheralConnection(p)
                }
                self.discoveredPeripheral = nil
                self.connectionStatus = .disconnected
                self.characteristics.removeAll()
                self.discoveredServices.removeAll()
                self.hasAttemptedAuth = false
                self.clearSession()

                if AppState.shared.isBLEAutoConnectEnabled && !self.isManuallyDisconnected {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        self.startScanning()
                    }
                }
            }
        }
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectionTimer?.invalidate()
        connectionTimer = nil
        connectingDeviceUUID = nil
        discoveredServices.removeAll()
        requestedServices.removeAll()
        characteristics.removeAll()
        hasAttemptedAuth = false
        clearSession()
        startRecoveryRound()
        let name = peripheral.name ?? "Unknown Device"
        let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        print("[BLE] Connected to \(name), Max Write Length: \(maxWrite)")
        connectionStatus = .connected
        peripheral.delegate = self
        peripheral.discoverServices([BLEConstants.serviceSystem, BLEConstants.serviceNotifications, BLEConstants.serviceMedia, BLEConstants.serviceClipboard])
        
        resetWatchdog()
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        peripheral.delegate = nil
        connectionTimer?.invalidate()
        connectionTimer = nil
        connectingDeviceUUID = nil
        print("[BLE] Failed to connect: \(error?.localizedDescription ?? "Unknown error")")
        connectionStatus = .disconnected
        discoveredPeripheral = nil
        characteristics.removeAll()
        discoveredServices.removeAll()
        hasAttemptedAuth = false
        clearSession()

        // Retry scanning after a delay
        if AppState.shared.isBLEAutoConnectEnabled && !isManuallyDisconnected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                self.startScanning()
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        peripheral.delegate = nil
        connectionTimer?.invalidate()
        connectionTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        
        print("[BLE] Disconnected: \(error?.localizedDescription ?? "clean")")
        connectionStatus = .disconnected
        connectingDeviceUUID = nil
        discoveredPeripheral = nil
        connectedDeviceName = nil
        characteristics.removeAll()
        chunkBuffers.removeAll()
        discoveredServices.removeAll()
        requestedServices.removeAll()
        hasAttemptedAuth = false
        clearSession()
        
        DispatchQueue.main.async {
            if AppState.shared.device?.ipAddress == "Bluetooth LE" || AppState.shared.device?.ipAddress == "BLE" {
                AppState.shared.device = nil
            }
        }
        
        authTimer?.invalidate()
        authTimer = nil
        staleTimer?.invalidate()
        staleTimer = nil
        if AppState.shared.isBLEAutoConnectEnabled && !isManuallyDisconnected {
            let delay = BLEReconnect.delay(failures: failedLinks)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.startScanning()
            }
        }
    }
}

extension BLECentralManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            print("[BLE] Error discovering services: \(error.localizedDescription)")
            return
        }
        guard let rawServices = peripheral.services as NSArray? else { return }
        let validServices = rawServices.compactMap { $0 as? CBService }
        for service in validServices {
            if !requestedServices.contains(service.uuid) {
                requestedServices.insert(service.uuid)
                peripheral.discoverCharacteristics(nil, for: service)
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            print("[BLE] Error discovering characteristics for \(service.uuid): \(error.localizedDescription)")
            return
        }
        guard let rawChars = service.characteristics as NSArray? else { return }
        let validChars = rawChars.compactMap { $0 as? CBCharacteristic }
        print("[BLE] Discovered \(validChars.count) characteristics for service \(service.uuid)")
        var alreadyNotifying: [CBUUID] = []
        for char in validChars {
            characteristics[char.uuid] = char

            if char.properties.contains(.notify) {
                if char.isNotifying {
                    alreadyNotifying.append(char.uuid)
                } else {
                    print("[BLE] Subscribing to \(char.uuid)")
                    peripheral.setNotifyValue(true, for: char)
                }
            }
        }

        discoveredServices.insert(service.uuid)
        print("[BLE] Services discovered: \(discoveredServices.count)/\(expectedServiceCount)")

        if discoveredServices.count >= expectedServiceCount {
            let found = Set(characteristics.keys.map { $0.uuidString.lowercased() })
            if linkRecovery.discovered(characteristics: found) == .wait, linkRecovery.staleSince != nil {
                print("[BLE] Cached services look stale, waiting for the phone to send a service change")
                scheduleStaleCheck()
            }
        }
        alreadyNotifying.forEach { handleRecovery(linkRecovery.subscribed($0.uuidString)) }
    }

    private func startRecoveryRound() {
        linkRecovery.newRound()
        staleTimer?.invalidate()
        staleTimer = nil
    }

    private func scheduleStaleCheck() {
        guard staleTimer == nil else { return }
        staleTimer = Timer.scheduledTimer(withTimeInterval: BLELinkRecovery.staleGrace, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.staleTimer = nil
                self.handleRecovery(self.linkRecovery.check())
            }
        }
    }

    private func handleRecovery(_ decision: BLELinkRecovery.Decision) {
        switch decision {
        case .startAuth:
            guard !hasAttemptedAuth, characteristics[BLEConstants.charAuthToken] != nil else { return }
            hasAttemptedAuth = true
            print("[BLE] All subscriptions confirmed, attempting authentication...")
            attemptAuthentication()
        case .drop(let reason):
            recoverLink(reason: reason)
        case .wait:
            break
        }
    }
    
    private func attemptAuthentication() {
        guard connectionStatus == .connected else { return }
        let token = SecretValue.read("bleAuthToken") ?? ""
        if !token.isEmpty {
            print("[BLE] Attempting authentication...")
            // Challenge-response only: the token itself is never sent, so there is nothing to replay and no
            // fallback for a peripheral to ask for it. A phone from before this scheme has to be updated.
            guard let opcode = BLEAuthPolicy.helloOpcode(phoneVersion: UserDefaults.standard.integer(forKey: "bleAuthVersion")),
                  let version = BLEAuthPolicy.version(forHello: opcode) else {
                print("[BLE] The phone's AirSync is too old for secure Bluetooth login. Update it and connect once over Wi-Fi.")
                disconnect()
                return
            }
            var nonce = Data(count: BLEConstants.authNonceBytes)
            let status = nonce.withUnsafeMutableBytes {
                SecRandomCopyBytes(kSecRandomDefault, BLEConstants.authNonceBytes, $0.baseAddress!)
            }
            guard status == errSecSuccess else { disconnect(); return }
            pendingClientNonce = nonce
            pendingServerNonce = nil
            pendingVersion = version
            clearSession()
            write(characteristicUUID: BLEConstants.charAuthToken, data: Data([opcode]) + nonce)
            authTimer?.invalidate()
            authTimer = Timer.scheduledTimer(withTimeInterval: Self.authTimeout, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.connectionStatus != .authenticated else { return }
                    self.recoverLink(reason: "authentication timed out")
                }
            }
        } else {
            print("[BLE] Auth token is empty, skipping auth and disconnecting because they have never paired")
            disconnect()
        }
    }
    
    private func continueChallenge(with data: Data) {
        guard let clientNonce = pendingClientNonce,
              let tokenData = SecretValue.read("bleAuthToken")?.data(using: .utf8) else {
            failChallenge()
            return
        }
        let proofSize = BLEConstants.authProofBytes
        if pendingServerNonce == nil {
            guard data.count == 1 + BLEConstants.authNonceBytes,
                  let opcode = data.first, BLEAuthPolicy.version(forHello: opcode) == pendingVersion else {
                failChallenge()
                return
            }
            let serverNonce = Data(data.dropFirst())
            pendingServerNonce = serverNonce
            let proof = BLEAuthPolicy.proof(label: "C", version: pendingVersion, token: tokenData, clientNonce: clientNonce, serverNonce: serverNonce)
            write(characteristicUUID: BLEConstants.charAuthToken, data: Data([BLEConstants.authProof]) + proof)
            return
        }
        guard let serverNonce = pendingServerNonce,
              data.count == 1 + proofSize, data.first == BLEConstants.authSuccess else {
            failChallenge()
            return
        }
        // The phone proves it knows the token too, so a look-alike peripheral cannot just say "success"
        let expected = BLEAuthPolicy.proof(label: "S", version: pendingVersion, token: tokenData, clientNonce: clientNonce, serverNonce: serverNonce)
        let received = Data(data.dropFirst())
        let matches = zip(expected, received).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
        pendingClientNonce = nil
        pendingServerNonce = nil
        guard matches else {
            failChallenge()
            return
        }
        if pendingVersion >= BLEAuthPolicy.encryptedVersion {
            guard let keyBase64 = WebSocketServer.shared.getSymmetricKeyBase64(),
                  let pairingKey = Data(base64Encoded: keyBase64) else {
                failChallenge()
                return
            }
            sendLock.lock()
            cipher = BLECipher(pairingKey: pairingKey, macNonce: clientNonce, phoneNonce: serverNonce)
            sendLock.unlock()
            frameBuffers.removeAll()
        }
        completeAuthentication()
        BLEClockSampler.shared.sessionStarted()
    }

    private func failChallenge() {
        print("[BLE] Auth Failed!")
        pendingClientNonce = nil
        pendingServerNonce = nil
        connectionStatus = .connected
        recoverLink(reason: "authentication failed")
    }

    private func recoverLink(reason: String) {
        guard let peripheral = discoveredPeripheral, connectionStatus != .authenticated else { return }
        failedLinks += 1
        print("[BLE] Dropping link (\(reason)), retrying in \(Int(BLEReconnect.delay(failures: failedLinks)))s")
        authTimer?.invalidate()
        authTimer = nil
        staleTimer?.invalidate()
        staleTimer = nil
        centralManager.cancelPeripheralConnection(peripheral)
    }

    private func rediscover(_ peripheral: CBPeripheral) {
        startRecoveryRound()
        authTimer?.invalidate()
        authTimer = nil
        characteristics.removeAll()
        chunkBuffers.removeAll()
        discoveredServices.removeAll()
        requestedServices.removeAll()
        hasAttemptedAuth = false
        pendingClientNonce = nil
        pendingServerNonce = nil
        clearSession()
        connectionStatus = .connected
        peripheral.discoverServices([BLEConstants.serviceSystem, BLEConstants.serviceNotifications, BLEConstants.serviceMedia, BLEConstants.serviceClipboard])
    }

    private func completeAuthentication() {
        print("[BLE] Auth Success!")
        failedLinks = 0
        authTimer?.invalidate()
        authTimer = nil
        staleTimer?.invalidate()
        staleTimer = nil
        connectionStatus = .authenticated
        let rawName = discoveredPeripheral?.name
        let devName = AppState.getPreferredDeviceName(fallback: rawName)
        connectedDeviceName = devName
        
        let bleDeviceId = discoveredPeripheral?.identifier.uuidString ?? ""
        DispatchQueue.main.async {
            if AppState.shared.device == nil || AppState.shared.device?.isBLE == true {
                AppState.shared.device = Device(
                    name: devName,
                    ipAddress: "BLE",
                    port: 0,
                    version: "1.0",
                    adbPorts: [],
                    deviceId: bleDeviceId
                )
            }
        }
        
        // Immediately notify Android of Mac status
        WebSocketServer.shared.sendMacStatusOverBLE()
        if cipher != nil { startHeartbeat() }
        
        // Also trigger a status update (which includes current media info)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            MacInfoSyncManager.shared.forceRefresh()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[BLE] Error updating value for characteristic \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        resetWatchdog()
        guard let data = characteristic.value else { return }

        if let cipher, characteristic.uuid != BLEConstants.charAuthResult {
            handleSealedUpdate(cipher: cipher, uuid: characteristic.uuid, data: data)
            return
        }

        switch characteristic.uuid {
        case BLEConstants.charAuthResult:
            if pendingClientNonce != nil {
                continueChallenge(with: data)
                return
            }
            if data.first == BLEConstants.authSuccess {
                completeAuthentication()
            } else {
                print("[BLE] Auth Failed!")
                connectionStatus = .connected // Revert to connected but not auth
            }
        case BLEConstants.charBatteryLevel:
            let level = Int(data.first ?? 0)
            print("[BLE] Received Android Battery: \(level)%")
            DispatchQueue.main.async {
                if AppState.shared.status == nil {
                    AppState.shared.status = DeviceStatus(battery: DeviceStatus.Battery(level: level, isCharging: false), isPaired: true, music: nil)
                } else {
                    AppState.shared.status?.battery.level = level
                }
            }
        case BLEConstants.charNotificationData, BLEConstants.charMediaState, BLEConstants.charClipboardDataNotify, BLEConstants.charDeviceName, BLEConstants.charNotificationDismissNotify, BLEConstants.charMacControl:
            handleChunkedUpdate(uuid: characteristic.uuid, data: data)
        default:
            break
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[BLE] Error writing value to characteristic \(characteristic.uuid): \(error.localizedDescription)")
            if characteristic.uuid == BLEConstants.charAuthToken, characteristics[characteristic.uuid] === characteristic {
                _ = linkRecovery.markStale()
                print("[BLE] Authentication write failed, waiting for the phone to send a service change")
                scheduleStaleCheck()
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[BLE] Error updating notification state for characteristic \(characteristic.uuid): \(error.localizedDescription)")
            if BLEReconnect.requiredNotifications.contains(characteristic.uuid.uuidString.lowercased()),
               characteristics[characteristic.uuid] === characteristic {
                _ = linkRecovery.markStale()
                print("[BLE] Subscription failed, waiting for the phone to send a service change")
                scheduleStaleCheck()
            }
        } else {
            print("[BLE] Notification state updated for \(characteristic.uuid): \(characteristic.isNotifying)")
            if characteristic.isNotifying, characteristics[characteristic.uuid] === characteristic {
                handleRecovery(linkRecovery.subscribed(characteristic.uuid.uuidString))
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverDescriptorsFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[BLE] Error discovering descriptors for \(characteristic.uuid): \(error.localizedDescription)")
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor descriptor: CBDescriptor, error: Error?) {
        if let error = error {
            print("[BLE] Error updating value for descriptor \(descriptor.uuid): \(error.localizedDescription)")
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        if let error = error {
            print("[BLE] Error writing value for descriptor \(descriptor.uuid): \(error.localizedDescription)")
        }
    }
    
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        print("[BLE] Peripheral ready to send write without response")
    }
    
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        print("[BLE] Services invalidated: \(invalidatedServices.map { $0.uuid.uuidString })")
        guard peripheral === discoveredPeripheral else { return }
        rediscover(peripheral)
    }
    
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        if let error = error {
            print("[BLE] Error reading RSSI: \(error.localizedDescription)")
        }
    }
    
    private func handleSealedUpdate(cipher: BLECipher, uuid: CBUUID, data: Data) {
        guard let frame = frameBuffers[uuid, default: BLEFrameReassembler()].add(data) else { return }
        guard let plain = cipher.open(frame, characteristic: uuid.uuidString) else {
            print("[BLE] Dropping frame on \(uuid): failed to open")
            return
        }
        switch uuid {
        case BLEConstants.charBatteryLevel:
            let level = Int(plain.first ?? 0)
            DispatchQueue.main.async {
                if AppState.shared.status == nil {
                    AppState.shared.status = DeviceStatus(battery: DeviceStatus.Battery(level: level, isCharging: false), isPaired: true, music: nil)
                } else {
                    AppState.shared.status?.battery.level = level
                }
            }
        case BLEConstants.charNotificationData, BLEConstants.charMediaState, BLEConstants.charClipboardDataNotify, BLEConstants.charDeviceName, BLEConstants.charNotificationDismissNotify, BLEConstants.charMacControl:
            BLETransportBridge.shared.handleIncoming(uuid: uuid, payload: String(decoding: plain, as: UTF8.self), sealed: true,
                                                     traceKey: "\(cipher.traceLabel):\(BLECipher.seq(of: frame))")
        default:
            break
        }
    }

    private func handleChunkedUpdate(uuid: CBUUID, data: Data) {
        guard let (current, total) = BLEChunkUtil.parseHeader(from: data) else { return }
        let payload = BLEChunkUtil.getPayload(from: data)
        
        var buffer = chunkBuffers[uuid] ?? [:]
        buffer[current] = payload
        chunkBuffers[uuid] = buffer
        
        if buffer.count == total {
            let completePayload = BLEChunkUtil.reassemble(chunks: buffer)
            print("[BLE] Received complete chunked payload for \(uuid)")
            chunkBuffers.removeValue(forKey: uuid)
            
            // Route to BLETransportBridge
            BLETransportBridge.shared.handleIncoming(uuid: uuid, payload: completePayload)
        }
    }
}
