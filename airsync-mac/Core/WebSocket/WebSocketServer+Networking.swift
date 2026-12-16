//
//  WebSocketServer+Networking.swift
//  airsync-mac
//

import Foundation
import UniformTypeIdentifiers
import Network
#if canImport(MobileCoreServices)
import MobileCoreServices
#endif

extension WebSocketServer {
    
    // MARK: - Local IP handling

    /// Retrieves the local IP address based on configuration.
    /// Supports binding to a specific adapter or auto-discovery of all available non-loopback interfaces.
    func getLocalIPAddress(adapterName: String?) -> String? {
        let adapters = getAvailableNetworkAdapters()

        if let adapterName = adapterName {
            if let exact = adapters.first(where: { $0.name == adapterName }) {
                self.lock.lock()
                let lastLogged = lastLoggedSelectedAdapter
                self.lock.unlock()
                
                if lastLogged?.name != exact.name || lastLogged?.address != exact.address {
                    print("[websocket] Selected adapter match: \(exact.name) -> \(exact.address)")
                    self.lock.lock()
                    lastLoggedSelectedAdapter = (exact.name, exact.address)
                    self.lock.unlock()
                }
                return exact.address
            }
        }

        // Auto mode
        if adapterName == nil {
            let allAddresses = adapters.map { $0.address }
            if !allAddresses.isEmpty {
                let joined = allAddresses.joined(separator: ",")
                
                self.lock.lock()
                let lastLogged = lastLoggedSelectedAdapter
                self.lock.unlock()
                
                if lastLogged?.address != joined {
                    print("[websocket] Auto-mode addresses: \(joined)")
                    self.lock.lock()
                    lastLoggedSelectedAdapter = ("auto", joined)
                    self.lock.unlock()
                }
                return joined
            }
        }

        return nil
    }

    func getAvailableNetworkAdapters() -> [(name: String, address: String)] {
        var adapters: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil

        if getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr {
            for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
                let interface = ptr.pointee
                let addrFamily = interface.ifa_addr.pointee.sa_family

                if addrFamily == UInt8(AF_INET),
                   let name = String(validatingUTF8: interface.ifa_name) {
                    var addr = interface.ifa_addr.pointee
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let result = getnameinfo(&addr,
                                             socklen_t(interface.ifa_addr.pointee.sa_len),
                                             &hostname,
                                             socklen_t(hostname.count),
                                             nil,
                                             socklen_t(0),
                                             NI_NUMERICHOST)
                    if result == 0 {
                        let address = String(cString: hostname)
                        if address != "127.0.0.1" {
                            adapters.append((name, address))
                        }
                    }
                }
            }
            freeifaddrs(ifaddr)
        }
        return adapters
    }

    /// The wired link arrives over `adb reverse`, so the phone reports 127.0.0.1 as its target address.
    func ipIsLoopback(_ ip: String) -> Bool {
        let v = ip.trimmingCharacters(in: .whitespaces).lowercased()
        return v == "127.0.0.1" || v == "localhost" || v == "::1" || v == "[::1]"
    }

    func ipIsPrivatePreferred(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") { return true }
        if ip.hasPrefix("10.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count > 1, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    // MARK: - Network Monitoring

    func startNetworkMonitoring() {
        networkPathMonitor?.cancel()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            self?.checkNetworkChange()
        }
        monitor.start(queue: networkMonitorQueue)
        networkPathMonitor = monitor
    }

    func stopNetworkMonitoring() {
        networkPathMonitor?.cancel()
        networkPathMonitor = nil
        DispatchQueue.main.async {
            self.lock.lock()
            self.networkMonitorTimer?.invalidate()
            self.networkMonitorTimer = nil
            self.lastKnownAdapters = []
            self.lock.unlock()
        }
    }

    /// Monitors network adapter state changes.
    /// Triggers a WebSocket server restart if the active IP address changes to maintain connectivity.
    func checkNetworkChange() {
        let adapters = getAvailableNetworkAdapters()
        let chosenIP = getLocalIPAddress(adapterName: AppState.shared.selectedNetworkAdapterName)

        self.lock.lock()
        let lastAddresses = lastKnownAdapters.map { $0.address }
        let currentAddresses = adapters.map { $0.address }
        let lastIP = lastKnownIP
        self.lock.unlock()

        if currentAddresses != lastAddresses {
            self.lock.lock()
            lastKnownAdapters = adapters
            self.lock.unlock()

            AppState.shared.revalidateNetworkAdapter()

            for adapter in adapters {
                let activeMark = (adapter.address == chosenIP) ? " [ACTIVE]" : ""
                print("[websocket] (network) \(adapter.name) -> \(adapter.address)\(activeMark)")
            }

            if let lastIP = lastIP, lastIP != chosenIP {
                print("[websocket] (network) IP changed from \(lastIP) to \(chosenIP ?? "N/A"), restarting WebSocket in 5 seconds")
                
                DispatchQueue.main.async {
                    self.lock.lock()
                    self.lastKnownIP = chosenIP
                    self.lock.unlock()
                    AppState.shared.shouldRefreshQR = true
                }
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    self.stop()
                    self.start(port: Defaults.serverPort)
                }
            } else if lastIP == nil {
                DispatchQueue.main.async {
                    self.lock.lock()
                    self.lastKnownIP = chosenIP
                    self.lock.unlock()
                }
            }
        }
    }

    // MARK: - Utils

    func mimeType(for url: URL) -> String? {
        let ext = url.pathExtension
        if ext.isEmpty { return nil }

        if #available(macOS 11.0, *) {
            if let ut = UTType(filenameExtension: ext) {
                return ut.preferredMIMEType
            }
        } else {
#if canImport(MobileCoreServices)
            if let uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension, ext as CFString, nil)?.takeRetainedValue() {
                if let mime = UTTypeCopyPreferredTagWithClass(uti, kUTTagClassMIMEType)?.takeRetainedValue() as String? {
                    return mime
                }
            }
#endif
        }
        return nil
    }
}


// MARK: - Wired (USB) link

/// Keeps `adb reverse tcp:<port> tcp:<port>` alive for any USB-attached phone, so the phone can reach this
/// server on its own 127.0.0.1:<port> through the cable. The phone prefers that route when a cable is attached
/// and falls back to Wi-Fi when it is not available. Nothing needs to be configured per connection.
///
/// Opt out with: defaults write <bundle id> wiredLinkEnabled -bool NO
final class UsbLinkManager {
    static let shared = UsbLinkManager()
    static let enabledKey = "wiredLinkEnabled"

    private let queue = DispatchQueue(label: "com.airsync.usblink", qos: .utility)
    private let stateLock = NSLock()
    private var timer: DispatchSourceTimer?
    private var adbPath: String?
    private var adbLookupCountdown = 0
    private var port: UInt16 = 6996
    private var knownSerials: Set<String> = []
    private var _isActive = false

    /// True while at least one USB phone has the reverse tunnel in place.
    /// ADBConnector reads this so it does not kill the adb server, which would drop the tunnel.
    var isActive: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isActive
    }

    private func setActive(_ value: Bool) {
        stateLock.lock(); _isActive = value; stateLock.unlock()
    }

    /// Safe to call repeatedly (e.g. after a server restart).
    func start(port: UInt16) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.port = port
            if self.timer != nil { return }
            if (UserDefaults.standard.object(forKey: UsbLinkManager.enabledKey) as? Bool) == false { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 1.0, repeating: 1.5, leeway: .milliseconds(300))
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            self.timer = t
            print("[usb-link] Watching for USB-attached phones")
        }
    }

    private func resolveADB() -> String? {
        if let adbPath = adbPath { return adbPath }
        if adbLookupCountdown > 0 { adbLookupCountdown -= 1; return nil }
        // Same lookup as ADBConnector, so both always talk to the same adb server version.
        if let found = ADBConnector.findExecutable(named: "adb", fallbackPaths: ADBConnector.possibleADBPaths) {
            adbPath = found
            return found
        }
        adbLookupCountdown = 20   // retry about every 30 s instead of on every poll
        return nil
    }

    private func poll() {
        guard let adb = resolveADB() else { setActive(false); return }

        // USB devices are the ones with a "usb:" field. Wireless entries never have it.
        let devices = run(adb, ["devices", "-l"])
        var serials: [String] = []
        for line in devices.split(separator: "\n") {
            let l = String(line)
            guard l.contains(" device "), l.contains(" usb:") else { continue }
            if let serial = l.split(separator: " ").first { serials.append(String(serial)) }
        }

        let mapping = "tcp:\(port) tcp:\(port)"
        var live = false
        for serial in serials {
            let existing = run(adb, ["-s", serial, "reverse", "--list"])
            if existing.contains(mapping) { live = true; continue }
            let result = run(adb, ["-s", serial, "reverse", "tcp:\(port)", "tcp:\(port)"]).lowercased()
            if result.contains("error") || result.contains("failed") || result.contains("not found") {
                print("[usb-link] adb reverse failed for \(serial): \(result.trimmingCharacters(in: .whitespacesAndNewlines))")
            } else {
                print("[usb-link] Wired tunnel up for \(serial) (phone can use 127.0.0.1:\(port))")
                live = true
            }
        }

        let current = Set(serials)
        if current != knownSerials {
            if current.isEmpty { print("[usb-link] USB phone detached") }
            knownSerials = current
        }
        setActive(live)
    }

    private func run(_ path: String, _ args: [String], timeout: TimeInterval = 4) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return "" }
        // Not on `queue`: that is blocked right here while we read.
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self)
    }
}
