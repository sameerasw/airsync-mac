//
//  ScrcpyStreamClient.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import Foundation
import Network
import Combine

class ScrcpyStreamClient: ObservableObject {
    static let shared = ScrcpyStreamClient()

    @Published var videoWidth: UInt32 = 0
    @Published var videoHeight: UInt32 = 0
    @Published var deviceName: String = "Device"
    @Published var notice: String?

    let frames = ScrcpyFrameHub()
    private var socket: ScrcpyVideoSocket?

    func connect(port: UInt16, onDisconnect: @escaping @Sendable () -> Void) async throws {
        disconnect()

        let frames = self.frames
        let decoder = ScrcpyVideoDecoder(
            onFrame: { frames.push($0) },
            onKeyframeNeeded: { ScrcpyControlClient.shared.requestKeyframe() }
        )
        let socket = ScrcpyVideoSocket(port: port, decoder: decoder, onDisconnect: onDisconnect)
        socket.onDeviceName = { [weak self, weak socket] name in
            DispatchQueue.main.async {
                guard let self, self.socket === socket else { return }
                self.deviceName = name
            }
        }
        socket.onVideoSize = { [weak self, weak socket] width, height in
            DispatchQueue.main.async {
                guard let self, self.socket === socket else { return }
                self.videoWidth = width
                self.videoHeight = height
            }
        }
        self.socket = socket
        try await socket.start()
    }

    func disconnect() {
        socket?.close()
        socket = nil
        frames.clear()
        if videoWidth != 0 { videoWidth = 0 }
        if videoHeight != 0 { videoHeight = 0 }
    }
}

nonisolated final class ScrcpyVideoSocket: @unchecked Sendable {
    var onDeviceName: (@Sendable (String) -> Void)?
    var onVideoSize: (@Sendable (UInt32, UInt32) -> Void)?

    private let queue = DispatchQueue(label: "com.sameerasw.airsync.scrcpy.stream", qos: .userInteractive)
    private let port: UInt16
    private let decoder: ScrcpyVideoDecoder
    private let onDisconnect: @Sendable () -> Void

    private var connection: NWConnection?
    private var startContinuation: CheckedContinuation<Void, Error>?
    private var deadline = DispatchTime.now()
    private var isClosed = false

    private static let maxPacketSize = 32 * 1024 * 1024

    init(port: UInt16, decoder: ScrcpyVideoDecoder, onDisconnect: @escaping @Sendable () -> Void) {
        self.port = port
        self.decoder = decoder
        self.onDisconnect = onDisconnect
    }

    static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        return NWParameters(tls: nil, tcp: tcp)
    }

    func start(timeout: TimeInterval = 8) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.isClosed else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.startContinuation = continuation
                self.deadline = .now() + timeout
                self.queue.asyncAfter(deadline: self.deadline) {
                    if self.startContinuation != nil { self.shutdown() }
                }
                self.attempt()
            }
        }
    }

    func close() {
        queue.async { self.shutdown() }
    }

    private func attempt() {
        guard !isClosed, let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: Self.parameters)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, connection === self.connection else { return }
            switch state {
            case .failed, .waiting:
                self.startContinuation != nil ? self.retry() : self.shutdown()
            default:
                break
            }
        }
        connection.start(queue: queue)

        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, connection === self.connection else { return }
            guard data?.count == 1, error == nil else {
                self.retry()
                return
            }
            self.startContinuation?.resume()
            self.startContinuation = nil
            self.readDeviceName()
        }
    }

    private func retry() {
        connection?.cancel()
        connection = nil
        guard DispatchTime.now() < deadline else {
            shutdown()
            return
        }
        queue.asyncAfter(deadline: .now() + 0.1) {
            if self.startContinuation != nil && self.connection == nil { self.attempt() }
        }
    }

    private func shutdown() {
        guard !isClosed else { return }
        isClosed = true
        connection?.cancel()
        connection = nil
        decoder.invalidate()
        if let startContinuation {
            self.startContinuation = nil
            startContinuation.resume(throwing: URLError(.cannotConnectToHost))
        } else {
            onDisconnect()
        }
    }

    private func read(_ count: Int, then handler: @escaping @Sendable (Data) -> Void) {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let self, !self.isClosed else { return }
            guard let data, data.count == count, error == nil else {
                self.shutdown()
                return
            }
            handler(data)
        }
    }

    private func readDeviceName() {
        read(64) { [self] data in
            let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            onDeviceName?(name)
            read(4) { [self] _ in readHeader() }
        }
    }

    private func readHeader() {
        read(12) { [self] data in
            let header = [UInt8](data)
            func value(_ range: Range<Int>) -> UInt64 {
                header[range].reduce(0) { $0 << 8 | UInt64($1) }
            }

            if header[0] & 0x80 != 0 {
                onVideoSize?(UInt32(value(4..<8)), UInt32(value(8..<12)))
                readHeader()
                return
            }

            let isConfig = value(0..<8) & (1 << 62) != 0
            let size = Int(value(8..<12))
            guard size > 0, size <= Self.maxPacketSize else {
                shutdown()
                return
            }
            read(size) { [self] payload in
                decoder.decode(payload, isConfig: isConfig)
                readHeader()
            }
        }
    }
}
