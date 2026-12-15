//
//  ScrcpyServerManager.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import Foundation
import AppKit

enum ScrcpySessionState {
    case connecting
    case streaming
    case failed(String)
}

private nonisolated struct ScrcpyError: LocalizedError {
    let message: String
    var canRetry = true
    var keepTrying = false
    var errorDescription: String? { message }
}

private struct ScrcpyTarget {
    let serial: String
}

final class ScrcpyServerManager {
    static let shared = ScrcpyServerManager()

    private let serverLocalPath = Bundle.main.path(forResource: "scrcpy-server", ofType: nil)
    private let serverRemotePath = "/data/local/tmp/scrcpy-server"
    private let serverVersion = "5.1"
    private let maxRetries = 3

    private var currentSession: UUID?
    private var sessionTask: Task<Void, Never>?
    private var cleanup: (() -> Void)?
    private var activeDevice: (adbPath: String, serial: String)?
    private var audioSocket: ScrcpyAudioSocket?
    private var isScreenOff = false
    private var blanksAutomatically = false
    private var isAutoBlankPaused = false
    private var isBlanked = false

    private var wantsBlank: Bool {
        blanksAutomatically && !isAutoBlankPaused ? !AppState.shared.isAndroidLocked : isScreenOff
    }

    func startMirroringSession(appState: AppState, streamClient: ScrcpyStreamClient, desktopMode: Bool = false, onState: @escaping (ScrcpySessionState) -> Void) -> UUID {
        teardown(streamClient: streamClient)

        let session = UUID()
        currentSession = session
        blanksAutomatically = UserDefaults.standard.turnScreenOff
        isAutoBlankPaused = false
        isScreenOff = false
        sessionTask = Task {
            await run(session: session, appState: appState, streamClient: streamClient, desktopMode: desktopMode, onState: onState)
        }
        return session
    }

    func stopMirroringSession(_ session: UUID?, streamClient: ScrcpyStreamClient) {
        guard let session, session == currentSession else { return }
        teardown(streamClient: streamClient)
    }

    func stopActiveSession() {
        guard currentSession != nil else { return }
        teardown(streamClient: ScrcpyStreamClient.shared)
    }

    private func teardown(streamClient: ScrcpyStreamClient) {
        if AppState.shared.isMediaGridOpen { closeMediaGrid() }
        currentSession = nil
        sessionTask?.cancel()
        sessionTask = nil
        disconnect(streamClient: streamClient)
    }

    private func disconnect(streamClient: ScrcpyStreamClient) {
        streamClient.disconnect()
        ScrcpyControlClient.shared.disconnect()
        audioSocket?.close()
        audioSocket = nil
        activeDevice = nil
        cleanup?()
        cleanup = nil
    }

    func setScreenOff(_ off: Bool) {
        guard currentSession != nil else { return }
        if off {
            isAutoBlankPaused = false
        } else if !AppState.shared.isAndroidLocked {
            isAutoBlankPaused = true
        }
        isScreenOff = off
        blank(off)
    }

    func phoneLockChanged() {
        guard activeDevice != nil, blanksAutomatically, !isAutoBlankPaused, wantsBlank != isBlanked else { return }
        blank(wantsBlank)
    }

    private func blank(_ off: Bool) {
        isBlanked = off
        ScrcpyControlClient.shared.setDisplayPower(on: !off)
    }

    func unlockDevice() {
        guard let device = activeDevice else { return }
        Task {
            _ = try? await runADB(device.adbPath, ["-s", device.serial, "shell", "input keyevent KEYCODE_WAKEUP KEYCODE_MENU"])
        }
    }

    func pullFile(_ remotePath: String, to destination: URL) async -> URL? {
        guard let device = activeDevice else { return nil }
        do {
            try await runADB(device.adbPath, ["-s", device.serial, "pull", remotePath, destination.path], timeout: 300)
            return FileManager.default.fileExists(atPath: destination.path) ? destination : nil
        } catch {
            return nil
        }
    }

    private func closeMediaGrid() {
        guard let device = activeDevice else { return }
        Task {
            _ = try? await runADB(device.adbPath, ["-s", device.serial, "shell", "am broadcast -a com.sameerasw.airsync.action.CLOSE_MEDIA_GRID -p com.sameerasw.airsync"])
        }
    }

    func toggleMediaGrid() {
        guard let device = activeDevice else { return }
        let command = AppState.shared.isMediaGridOpen
            ? "am broadcast -a com.sameerasw.airsync.action.CLOSE_MEDIA_GRID -p com.sameerasw.airsync"
            : "am start -n com.sameerasw.airsync/.presentation.ui.activities.MirrorMediaGridActivity"
        Task {
            _ = try? await runADB(device.adbPath, ["-s", device.serial, "shell", command])
        }
    }

    func importFiles(_ urls: [URL], streamClient: ScrcpyStreamClient) {
        guard let device = activeDevice else { return }
        Task {
            for url in urls {
                let isPackage = url.pathExtension.lowercased() == "apk"
                let name = url.lastPathComponent
                streamClient.notice = isPackage ? "Installing \(name)…" : "Copying \(name)…"
                let arguments = isPackage ? ["install", "-r", url.path] : ["push", url.path, "/sdcard/Download/"]
                do {
                    try await runADB(device.adbPath, ["-s", device.serial] + arguments, timeout: 600)
                    streamClient.notice = isPackage ? "Installed \(name)" : "Copied \(name) to Download"
                    if !isPackage { await copyToPhoneClipboard(name, device: device) }
                } catch {
                    streamClient.notice = isPackage ? "Couldn’t install \(name)" : "Couldn’t copy \(name)"
                }
                try? await Task.sleep(for: .seconds(2))
            }
            streamClient.notice = nil
        }
    }

    private func copyToPhoneClipboard(_ name: String, device: (adbPath: String, serial: String)) async {
        let path = "/sdcard/Download/\(name)".replacingOccurrences(of: "'", with: "'\\''")
        let command = "am broadcast -a com.sameerasw.airsync.action.SET_CLIPBOARD_FILE -p com.sameerasw.airsync --es path '\(path)'"
        _ = try? await runADB(device.adbPath, ["-s", device.serial, "shell", command])
    }

    private func run(session: UUID, appState: AppState, streamClient: ScrcpyStreamClient, desktopMode: Bool, onState: @escaping (ScrcpySessionState) -> Void) async {
        var retries = 0

        while session == currentSession {
            onState(.connecting)
            var failure = ScrcpyError(message: "Connection to the device was lost.")

            do {
                let ended = try await connect(session: session, appState: appState, streamClient: streamClient, desktopMode: desktopMode)
                guard session == currentSession else { return }
                onState(.streaming)

                let startedAt = Date()
                for await _ in ended {}
                if Date().timeIntervalSince(startedAt) > 20 { retries = 0 }
            } catch let error as ScrcpyError {
                failure = error
            } catch {
                failure = ScrcpyError(message: error.localizedDescription)
            }

            guard session == currentSession else { return }
            print("[ScrcpyServerManager] Session interrupted: \(failure.message)")
            disconnect(streamClient: streamClient)

            guard failure.canRetry || failure.keepTrying, retries < maxRetries else {
                onState(.failed("Couldn't connect to the device"))
                return
            }
            retries += 1
            try? await Task.sleep(for: .seconds(failure.keepTrying ? 3 : retries))
        }
    }

    private func connect(session: UUID, appState: AppState, streamClient: ScrcpyStreamClient, desktopMode: Bool) async throws -> AsyncStream<Void> {
        guard let serverLocalPath else {
            throw ScrcpyError(message: "scrcpy-server is missing from the app bundle.", canRetry: false)
        }
        guard let adbPath = ADBConnector.findExecutable(named: "adb", fallbackPaths: ADBConnector.possibleADBPaths) else {
            throw ScrcpyError(message: "ADB was not found on this Mac.", canRetry: false)
        }

        let target = try await resolveTarget(appState: appState)
        let adb = ["-s", target.serial]

        try await runADB(adbPath, adb + ["push", serverLocalPath, serverRemotePath], timeout: 30)
        try ensureCurrent(session)

        let scid = String(format: "%08x", UInt32.random(in: 1...0x7FFF_FFFF))
        let forwardOutput = try await runADB(adbPath, adb + ["forward", "tcp:0", "localabstract:scrcpy_\(scid)"])
        guard let port = UInt16(forwardOutput.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ScrcpyError(message: "Failed to forward a port to the device.")
        }

        var serverProcess: Process?
        let release = {
            let process = serverProcess
            Task.detached {
                try? await Task.sleep(for: .seconds(2))
                process?.terminate()
                _ = try? await runADB(adbPath, adb + ["forward", "--remove", "tcp:\(port)"])
                _ = try? await runADB(adbPath, adb + ["shell", "pkill -f 'scid=\(scid)' ; true"])
            }
        }
        guard session == currentSession else {
            release()
            throw CancellationError()
        }
        cleanup = release

        let playsAudio = !UserDefaults.standard.noAudio
        var arguments = adb + [
            "shell", "CLASSPATH=\(serverRemotePath)",
            "app_process", "/", "com.genymobile.scrcpy.Server", serverVersion,
            "scid=\(scid)", "tunnel_forward=true", "control=true",
            "audio=\(playsAudio)", "audio_codec=raw",
            "stay_awake=\(UserDefaults.standard.stayAwake)",
            "video_codec=h265", "max_fps=60",
            "video_bit_rate=\(appState.scrcpyBitrate * 1_000_000)"
        ]
        if desktopMode {
            let dpi = UserDefaults.standard.scrcpyDesktopDpi
            arguments.append(dpi.isEmpty ? "new_display=1920x1080" : "new_display=1920x1080/\(dpi)")
            arguments.append("flex_display=true")
        } else {
            arguments.append("max_size=\(appState.scrcpyResolution)")
        }
        serverProcess = try launchServer(adbPath, arguments)

        let (ended, endedContinuation) = AsyncStream<Void>.makeStream()
        try await streamClient.connect(port: port) {
            endedContinuation.finish()
        }
        try ensureCurrent(session)
        if playsAudio {
            let audio = ScrcpyAudioSocket()
            audioSocket = audio
            try await audio.start(port: port)
            try ensureCurrent(session)
        }
        ScrcpyControlClient.shared.connect(port: port) { text in
            DispatchQueue.main.async {
                let pasteboard = NSPasteboard.general
                guard !text.isEmpty, pasteboard.string(forType: .string) != text else { return }
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            }
        }
        if UserDefaults.standard.directKeyInput {
            ScrcpyControlClient.shared.createKeyboard()
        }
        isBlanked = false
        if wantsBlank {
            blank(true)
        }
        activeDevice = (adbPath, target.serial)
        return ended
    }

    private func ensureCurrent(_ session: UUID) throws {
        if session != currentSession { throw CancellationError() }
    }

    private func resolveTarget(appState: AppState) async throws -> ScrcpyTarget {
        if appState.wiredAdbEnabled {
            let devices = await withCheckedContinuation { continuation in
                ADBConnector.getWiredDevices { continuation.resume(returning: $0) }
            }
            let mapped = appState.selectedWiredSerial ?? (appState.device?.deviceId).flatMap { appState.deviceAdbSerials[$0] }
            if let device = devices.first(where: { $0.serial == mapped }) ?? devices.first {
                await MainActor.run {
                    appState.adbConnected = true
                    appState.adbConnectionMode = .wired
                }
                return ScrcpyTarget(serial: device.serial)
            }
            print("[ScrcpyServerManager] No USB device available, falling back to wireless ADB")
        }
        if let serial = await resolveWirelessSerial(appState: appState) {
            await MainActor.run {
                appState.adbConnected = true
                appState.adbConnectionMode = .wireless
            }
            return ScrcpyTarget(serial: serial)
        }
        throw ScrcpyError(message: "No ADB device detected.", keepTrying: true)
    }

    private func resolveWirelessSerial(appState: AppState) async -> String? {
        guard let adbPath = ADBConnector.findExecutable(named: "adb", fallbackPaths: ADBConnector.possibleADBPaths) else { return nil }

        let storedIP = appState.adbConnectedIP
        let deviceIP = appState.device.flatMap { $0.isRegularConnection ? $0.ipAddress : nil } ?? ""
        let ips = [storedIP, deviceIP].filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        guard !ips.isEmpty else { return nil }

        var ports = (appState.device?.adbPorts ?? []).compactMap { UInt16($0) }
        if !ports.contains(appState.adbPort) { ports.insert(appState.adbPort, at: 0) }

        let listing = (try? await runADB(adbPath, ["devices"])) ?? ""
        let online = Set(listing.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return parts.count >= 2 && parts[1] == "device" ? String(parts[0]) : nil
        })
        if !storedIP.isEmpty, online.contains("\(storedIP):\(appState.adbPort)") {
            return "\(storedIP):\(appState.adbPort)"
        }

        for ip in ips {
            for port in ports {
                let address = "\(ip):\(port)"
                let output = (try? await runADB(adbPath, ["connect", address], timeout: 8)) ?? ""
                if output.lowercased().contains("connected to") {
                    await MainActor.run {
                        appState.adbPort = port
                        appState.adbConnectedIP = ip
                    }
                    return address
                }
            }
        }

        await MainActor.run {
            if !appState.adbConnecting {
                ADBConnector.connectToADB(ip: ips[0], killServer: false)
            }
        }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(500))
            let connecting = await MainActor.run { appState.adbConnecting }
            if !connecting { break }
        }
        let refreshed = (try? await runADB(adbPath, ["devices"])) ?? ""
        let ip = appState.adbConnectedIP
        let address = "\(ip):\(appState.adbPort)"
        if !ip.isEmpty, refreshed.split(separator: "\n").contains(where: { $0.hasPrefix(address) && $0.contains("device") && !$0.contains("offline") }) {
            return address
        }
        return nil
    }

    private func launchServer(_ adbPath: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = arguments

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { @Sendable handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let output = String(data: data, encoding: .utf8) {
                print("[scrcpy-server] \(output.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        try process.run()
        return process
    }
}

@discardableResult
private nonisolated func runADB(_ adbPath: String, _ arguments: [String], timeout: TimeInterval = 10) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: adbPath)
            process.arguments = arguments

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
                return
            }

            let watchdog = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()

            guard process.terminationStatus == 0 else {
                continuation.resume(throwing: ScrcpyError(message: "ADB \(arguments.dropFirst(2).first ?? "command") failed."))
                return
            }
            continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
        }
    }
}
