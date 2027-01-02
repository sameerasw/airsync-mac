//
//  WebSocketServer.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-28.
//

import Foundation
import Swifter
import CryptoKit
import UserNotifications
import Combine
import Network

class WebSocketServer: ObservableObject {
    static let shared = WebSocketServer()
    
    internal var server = HttpServer()
    internal var activeSessions: [WebSocketSession] = []
    internal var primarySessionID: ObjectIdentifier?
    internal var pingTimer: Timer?
    internal let pingInterval: TimeInterval = 25.0
    internal var lastActivity: [ObjectIdentifier: Date] = [:]
    internal var sessionAuth: [ObjectIdentifier: (session: WebSocketSession, auth: SessionAuth)] = [:]
    internal let authenticatedDevices = AuthenticatedDevices()
    internal var outbox = Outbox()
    internal var recentIds = RecentIds()
    internal weak var outboxSession: WebSocketSession?
    internal let activityTimeout: TimeInterval = 75.0
    
    /// Numeric IP of the connected phone's WebSocket session (the real socket peer, not the IP the
    /// phone reports about itself, which can be a VPN address).
    func primaryPeerHost() -> String? {
        lock.lock()
        // Fail closed: without a primary session there is no trustworthy phone address.
        let session = activeSessions.first { ObjectIdentifier($0) == primarySessionID }
        lock.unlock()
        guard let socket = session?.socket else { return nil }
        // Swifter's peername() uses a 16-byte sockaddr, too small for the IPv6 (IPv4-mapped) peers
        // of our dual-stack listener, so read the descriptor and use sockaddr_storage instead.
        guard let fd = Mirror(reflecting: socket).children
            .first(where: { $0.label == "socketFileDescriptor" })?.value as? Int32 else { return nil }
        var storage = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let ok = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &len) == 0 }
        }
        guard ok else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            }
        }
        return rc == 0 ? String(cString: host) : nil
    }

    @Published var symmetricKey: SymmetricKey?
    @Published var localPort: UInt16?
    @Published var localIPAddress: String?
    @Published var connectedDevice: Device?
    @Published var notifications: [Notification] = []
    @Published var deviceStatus: DeviceStatus?

    internal var lastKnownIP: String?
    internal var isRestarting: Bool = false
    // Recovery state: start() retries on its own until a listener is up, and wake / network-return
    // restart a server that no longer has a usable socket
    internal var shouldRun = false
    internal var startRetryCount = 0
    internal var startRetryWorkItem: DispatchWorkItem?
    internal var networkWasDown = false
    internal var wakeObserver: NSObjectProtocol?
    internal var networkMonitorTimer: Timer?
    internal var networkPathMonitor: NWPathMonitor?
    internal let networkMonitorQueue = DispatchQueue(label: "com.airsync.networkmonitor", qos: .utility)
    internal let networkCheckInterval: TimeInterval = 10.0
    internal let lock = NSRecursiveLock()
    internal let jsonDecoder = JSONDecoder()
    
    internal var servers: [String: HttpServer] = [:]
    internal var isListeningOnAll = false

    internal var lastKnownAdapters: [(name: String, address: String)] = []
    internal var lastLoggedSelectedAdapter: (name: String, address: String)? = nil

    init() {
        loadOrGenerateSymmetricKey()
        setupWebSocket(for: server)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let err = error {
                print("[websocket] Notification auth error: \(err)")
            } else {
                print("[websocket] Notification permission granted: \(granted)")
            }
        }
    }

    /// Starts the WebSocket server on the specified port.
    /// Handles binding to a specific network adapter or all available interfaces if "auto" is selected.
    func start(port: UInt16 = Defaults.serverPort) {
        lock.lock()
        shouldRun = true
        lock.unlock()
        observeWakeIfNeeded()

        DispatchQueue.main.async {
            AppState.shared.webSocketStatus = .starting
        }

        let adapterName = AppState.shared.selectedNetworkAdapterName
        let adapters = getAvailableNetworkAdapters()
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            
            do {
                guard port > 0 && port <= 65_535 else {
                    let msg = "[websocket] Invalid port \(port)."
                    DispatchQueue.main.async { AppState.shared.webSocketStatus = .failed(error: msg) }
                    return
                }

                self.lock.lock()
                self.stopAllServers()
                
                if let specificAdapter = adapterName {
                    self.isListeningOnAll = false
                    let server = HttpServer()
                    self.setupWebSocket(for: server)
                    try server.start(in_port_t(port))
                    self.servers[specificAdapter] = server
                    self.noteStartSucceeded()
                    
                    let ip = self.getLocalIPAddress(adapterName: specificAdapter)
                    DispatchQueue.main.async {
                        self.localPort = port
                        self.localIPAddress = ip
                        AppState.shared.webSocketStatus = .started(port: port, ip: ip)
                        self.lastKnownIP = ip
                    }
                    print("[websocket] WebSocket server started at ws://\(ip ?? "unknown"):\(port)/socket on \(specificAdapter)")
                } else {
                    self.isListeningOnAll = true
                    var startedAny = false
                    for adapter in adapters {
                        do {
                            let server = HttpServer()
                            self.setupWebSocket(for: server)
                            if !startedAny {
                                try server.start(in_port_t(port))
                                self.servers["any"] = server
                                startedAny = true
                            }
                        } catch {
                            print("[websocket] Failed to start on \(adapter.name): \(error)")
                        }
                    }
                    
                    if !startedAny {
                        // No adapter is up yet (boot, wake, Wi-Fi toggle): keep trying instead of
                        // staying on "starting" forever
                        print("[websocket] No listener could be started, will retry")
                        self.scheduleStartRetry(port: port)
                    }

                    if startedAny {
                        self.noteStartSucceeded()
                        let ipList = self.getLocalIPAddress(adapterName: nil)
                        DispatchQueue.main.async {
                            self.localPort = port
                            self.localIPAddress = "Multiple"
                            AppState.shared.webSocketStatus = .started(port: port, ip: "Multiple")
                            self.lastKnownIP = ipList
                        }
                        print("[websocket] WebSocket server started on all available adapters at port \(port)")
                    }
                }
                self.lock.unlock()

                self.startNetworkMonitoring()
            } catch {
                self.lock.unlock()
                DispatchQueue.main.async { AppState.shared.webSocketStatus = .failed(error: "\(error)") }
                print("[websocket] Failed to start: \(error), will retry")
                self.scheduleStartRetry(port: port)
                self.startNetworkMonitoring()
            }
        }
    }

    internal func stopAllServers() {
        for (_, server) in servers {
            server.stop()
        }
        servers.removeAll()
    }

    func stop() {
        lock.lock()
        shouldRun = false
        startRetryWorkItem?.cancel()
        startRetryWorkItem = nil
        startRetryCount = 0
        let known = activeSessions
        stopAllServers()
        activeSessions.removeAll()
        sessionAuth.removeAll()
        primarySessionID = nil
        stopPing()
        lock.unlock()
        // Swifter closes only the sockets it has finished registering, so a session that connected
        // just before could live on unknown to us, and the phone kept "Connected" forever.
        // Closed here the phone notices and connects again. Off the lock and the main thread: a socket
        // of a vanished peer can block.
        if !known.isEmpty {
            DispatchQueue.global(qos: .utility).async { known.forEach { $0.socket.close() } }
        }
        DispatchQueue.main.async { AppState.shared.webSocketStatus = .stopped }
        stopNetworkMonitoring()
    }

    /// Configures WebSocket routes and event callbacks.
    /// Handles message decryption before passing payload to the message router.
    private func setupWebSocket(for server: HttpServer) {
        server["/socket"] = websocket(
            text: { [weak self] session, text in
                guard let self = self else { return }
                guard let key = self.symmetricKey else {
                    print("[websocket] No pairing key loaded, dropping message")
                    return
                }
                guard let data = decryptMessageToData(text, using: key), !data.isEmpty else { return }

                guard let nonce = ReplayGuard.nonce(ofBase64: text),
                      ReplayGuard.shared.firstSighting(of: nonce) else {
                    print("[websocket] Dropping replayed message")
                    return
                }

                self.receive(data, from: session)
            },
            binary: { [weak self] session, _ in
                self?.lock.lock()
                self?.lastActivity[ObjectIdentifier(session)] = Date()
                self?.lock.unlock()
                DispatchQueue.main.async {
                    if AppState.shared.isConnectionWeak {
                        AppState.shared.isConnectionWeak = false
                    }
                }
            },
            connected: { [weak self] session in
                guard let self = self else { return }
                Self.disableNagle(session.socket)
                self.lock.lock()
                let sessionId = ObjectIdentifier(session)
                self.lastActivity[sessionId] = Date()
                self.sessionAuth[sessionId] = (session, SessionAuth())
                self.activeSessions.append(session)
                let sessionCount = self.activeSessions.count
                self.lock.unlock()
                print("[websocket] Session \(sessionId) connected.")

                // The primary session is only assigned in handleDeviceHandshake, after a message from
                // this socket has decrypted: an unauthenticated socket must not hold the slot.

                if sessionCount == 1 {
                    MacRemoteManager.shared.startVolumeMonitoring()
                    self.startPing()
                }
            },
            disconnected: { [weak self] session in
                guard let self = self else { return }
                self.lock.lock()
                self.activeSessions.removeAll(where: { $0 === session })
                if self.sessionAuth[ObjectIdentifier(session)]?.session === session {
                    self.sessionAuth.removeValue(forKey: ObjectIdentifier(session))
                }
                let sessionCount = self.activeSessions.count
                let wasPrimary = (ObjectIdentifier(session) == self.primarySessionID)
                if wasPrimary { self.primarySessionID = nil }
                self.lock.unlock()
                
                if sessionCount == 0 {
                    MacRemoteManager.shared.stopVolumeMonitoring()
                    self.stopPing()
                }
                
                if wasPrimary {
                    DispatchQueue.main.async {
                        AppState.shared.disconnectDevice(manual: false)
                        ADBConnector.disconnectADB()
                        AppState.shared.adbConnected = false
                        // Guard against cascading restarts from multiple disconnected callbacks
                        self.restartServer()
                    }
                }
            }
        )
    }

    // MARK: - Crypto Helpers
    
    func loadOrGenerateSymmetricKey() {
        if let savedKey = SecretValue.read("encryptionKey") {
            if let keyData = pairingKeyData(savedKey) {
                symmetricKey = SymmetricKey(data: keyData)
            } else {
                print("[websocket] Stored pairing key is malformed, reset the key to pair again")
                symmetricKey = nil
            }
        } else {
            let base64Key = generateSymmetricKey()
            SecretValue.write(base64Key, for: "encryptionKey")
            if let keyData = Data(base64Encoded: base64Key) {
                symmetricKey = SymmetricKey(data: keyData)
            }
        }
    }

    func resetSymmetricKey() {
        lock.lock()
        let sessions = activeSessions
        lock.unlock()
        DispatchQueue.global(qos: .utility).async { sessions.forEach { $0.socket.close() } }
        BLECentralManager.shared.disconnect()
        authenticatedDevices.removeAll()
        clearOutbox()
        SecretValue.remove("bleAuthToken")
        UserDefaults.standard.removeObject(forKey: "bleAuthVersion")
        SecretValue.remove("encryptionKey")
        loadOrGenerateSymmetricKey()
    }

    func getSymmetricKeyBase64() -> String? {
        guard let key = symmetricKey else { return nil }
        return key.withUnsafeBytes { Data($0).base64EncodedString() }
    }

    func setEncryptionKey(base64Key: String) {
        clearOutbox()
        if let data = pairingKeyData(base64Key) {
            symmetricKey = SymmetricKey(data: data)
        }
    }
    
    func wakeUpLastConnectedDevice() {
        QuickConnectManager.shared.wakeUpLastConnectedDevice()
    }

    // MARK: - Restart Helper

    /// Single entry-point for all server restart logic.
    /// Guarded by `isRestarting` to prevent cascading calls from multiple
    /// simultaneous `disconnected` callbacks or stale-ping handlers.
    /// Waits 1.5 s before restarting so any remaining callbacks finish first,
    /// then re-broadcasts presence so Android can rediscover the Mac.
    func restartServer() {
        self.lock.lock()
        guard !isRestarting else {
            self.lock.unlock()
            print("[websocket] Restart already in progress – skipping duplicate request")
            return
        }
        isRestarting = true
        let port = self.localPort ?? Defaults.serverPort
        let sessionsAtSchedule = self.activeSessions
        self.lock.unlock()

        print("[websocket] Scheduling server restart in 1.5 s…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            // The phone often reconnects within these 1.5 s (its AirSync restarted, the network came
            // back). Restarting then dropped that new session while its socket stayed open: the phone
            // showed "Connected" and nothing went either way. Only a session that was not there when the
            // restart was scheduled counts: a dead one (phone vanished without closing) still sits in
            // activeSessions and is exactly what this restart has to clear. Kept as instances, not
            // identifiers, so a freed address cannot be mistaken for a new session.
            self.lock.lock()
            let reconnected = self.activeSessions.contains { current in
                !sessionsAtSchedule.contains { $0 === current }
            }
            if reconnected { self.isRestarting = false }
            self.lock.unlock()
            if reconnected {
                print("[websocket] A device reconnected meanwhile - server restart skipped")
                return
            }
            self.stop()
            self.start(port: port)

            // Re-announce presence immediately after restart so Android can find us
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                DiscoveryManager.shared.broadcastBurst()
                self.lock.lock()
                self.isRestarting = false
                self.lock.unlock()
                print("[websocket] Server restart complete. Presence re-broadcast sent.")
            }
        }
    }

    // Swifter writes each frame as three send() calls and leaves Nagle on, so small frames such as
    // acks and pongs wait for the phone's delayed ACK.
    static func disableNagle(_ socket: Swifter.Socket) {
        guard let fd = Mirror(reflecting: socket).children.first(where: { $0.label == "socketFileDescriptor" })?.value as? Int32 else {
            return
        }
        var enabled: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &enabled, socklen_t(MemoryLayout<Int32>.size))
    }

}
