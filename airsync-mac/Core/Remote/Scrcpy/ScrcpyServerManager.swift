//
//  ScrcpyServerManager.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import Foundation

enum ScrcpySessionState {
    case connecting
    case streaming
    case failed(String)
}

private nonisolated struct ScrcpyError: LocalizedError {
    let message: String
    var canRetry = true
    var errorDescription: String? { message }
}

private struct ScrcpyTarget {
    let serial: String
    let isWireless: Bool
}

final class ScrcpyServerManager {
    static let shared = ScrcpyServerManager()

    private let serverLocalPath = Bundle.main.path(forResource: "scrcpy-server", ofType: nil)
    private let serverRemotePath = "/data/local/tmp/scrcpy-server"
    private let serverVersion = "4.1"
    private let maxRetries = 3

    private var currentSession: UUID?
    private var sessionTask: Task<Void, Never>?
    private var cleanup: (() -> Void)?

    func startMirroringSession(appState: AppState, streamClient: ScrcpyStreamClient, desktopMode: Bool = false, onState: @escaping (ScrcpySessionState) -> Void) -> UUID {
        teardown(streamClient: streamClient)

        let session = UUID()
        currentSession = session
        sessionTask = Task {
            await run(session: session, appState: appState, streamClient: streamClient, desktopMode: desktopMode, onState: onState)
        }
        return session
    }

    func stopMirroringSession(_ session: UUID?, streamClient: ScrcpyStreamClient) {
        guard let session, session == currentSession else { return }
        teardown(streamClient: streamClient)
    }

    private func teardown(streamClient: ScrcpyStreamClient) {
        currentSession = nil
        sessionTask?.cancel()
        sessionTask = nil
        streamClient.disconnect()
        ScrcpyControlClient.shared.disconnect()
        cleanup?()
        cleanup = nil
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
            streamClient.disconnect()
            ScrcpyControlClient.shared.disconnect()
            cleanup?()
            cleanup = nil

            guard failure.canRetry, retries < maxRetries else {
                onState(.failed(failure.message))
                return
            }
            retries += 1
            try? await Task.sleep(for: .seconds(retries))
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
            serverProcess?.terminate()
            Task.detached {
                _ = try? await runADB(adbPath, adb + ["forward", "--remove", "tcp:\(port)"])
                _ = try? await runADB(adbPath, adb + ["shell", "pkill -f 'scid=\(scid)' ; true"])
            }
        }
        guard session == currentSession else {
            release()
            throw CancellationError()
        }
        cleanup = release

        var arguments = adb + [
            "shell", "CLASSPATH=\(serverRemotePath)",
            "app_process", "/", "com.genymobile.scrcpy.Server", serverVersion,
            "scid=\(scid)", "tunnel_forward=true", "audio=false", "control=true",
            "clipboard_autosync=false", "video_codec=h265", "max_fps=60",
            "video_bit_rate=\(target.isWireless ? 6_000_000 : 8_000_000)"
        ]
        if desktopMode {
            let dpi = UserDefaults.standard.scrcpyDesktopDpi
            arguments.append(dpi.isEmpty ? "new_display=1920x1080" : "new_display=1920x1080/\(dpi)")
            arguments.append("flex_display=true")
        } else {
            arguments.append("max_size=1440")
        }
        serverProcess = try launchServer(adbPath, arguments)

        let (ended, endedContinuation) = AsyncStream<Void>.makeStream()
        try await streamClient.connect(port: port) {
            endedContinuation.finish()
        }
        try ensureCurrent(session)
        ScrcpyControlClient.shared.connect(port: port)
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
                return ScrcpyTarget(serial: device.serial, isWireless: false)
            }
        }
        if appState.adbConnected && !appState.adbConnectedIP.isEmpty {
            return ScrcpyTarget(serial: "\(appState.adbConnectedIP):\(appState.adbPort)", isWireless: true)
        }
        throw ScrcpyError(message: "No ADB device detected. Please connect your device via USB or Wi-Fi.", canRetry: false)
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
