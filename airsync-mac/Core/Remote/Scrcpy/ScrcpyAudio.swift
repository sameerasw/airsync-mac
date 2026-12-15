//
//  ScrcpyAudio.swift
//  AirSync
//

import Foundation
import Network
import AVFoundation

nonisolated final class ScrcpyAudioSocket: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.sameerasw.airsync.scrcpy.audio", qos: .userInteractive)
    private var connection: NWConnection?
    private var player: ScrcpyAudioPlayer?
    private var startContinuation: CheckedContinuation<Void, Error>?

    private static let rawCodec: UInt32 = 0x0072_6177
    private static let maxPacketSize = 1024 * 1024

    func start(port: UInt16) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                    continuation.resume(throwing: URLError(.badURL))
                    return
                }
                let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: ScrcpyVideoSocket.parameters)
                self.connection = connection
                self.startContinuation = continuation
                connection.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        self?.finishStart(nil)
                        self?.readCodec()
                    case .failed, .waiting, .cancelled:
                        self?.finishStart(URLError(.cannotConnectToHost))
                    default:
                        break
                    }
                }
                connection.start(queue: self.queue)
            }
        }
    }

    func close() {
        queue.async {
            self.finishStart(CancellationError())
            self.connection?.cancel()
            self.connection = nil
            self.player?.stop()
            self.player = nil
        }
    }

    private func finishStart(_ error: Error?) {
        guard let continuation = startContinuation else { return }
        startContinuation = nil
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    private func read(_ count: Int, then handler: @escaping @Sendable (Data) -> Void) {
        connection?.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            guard let data, data.count == count, error == nil else { return }
            handler(data)
        }
    }

    private func readCodec() {
        read(4) { [self] data in
            let codec = data.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard codec == Self.rawCodec else {
                print("[ScrcpyAudioSocket] Audio unavailable on device (\(codec))")
                return
            }
            player = ScrcpyAudioPlayer()
            readHeader()
        }
    }

    private func readHeader() {
        read(12) { [self] header in
            let size = header.suffix(4).reduce(0) { $0 << 8 | Int($1) }
            guard size > 0, size <= Self.maxPacketSize else { return }
            read(size) { [self] payload in
                player?.play(payload)
                readHeader()
            }
        }
    }
}

nonisolated final class ScrcpyAudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let lock = NSLock()
    private var queuedFrames = 0

    private let cushionFrames = 2_400
    private let maxQueuedFrames = 12_000

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    func play(_ pcm: Data) {
        let frames = pcm.count / 4
        guard frames > 0 else { return }

        if !engine.isRunning {
            lock.withLock { queuedFrames = 0 }
            node.stop()
            do {
                try engine.start()
            } catch {
                return
            }
        }

        let queued = lock.withLock { queuedFrames }
        guard queued < maxQueuedFrames else { return }
        if queued == 0 { schedule(silence: cushionFrames) }

        guard let buffer = makeBuffer(frames: frames), let channels = buffer.floatChannelData else { return }
        pcm.withUnsafeBytes { raw in
            for frame in 0..<frames {
                for channel in 0..<2 {
                    let sample = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: (frame * 2 + channel) * 2, as: Int16.self))
                    channels[channel][frame] = Float(sample) / 32768
                }
            }
        }
        schedule(buffer)
    }

    func stop() {
        node.stop()
        engine.stop()
    }

    private func makeBuffer(frames: Int) -> AVAudioPCMBuffer? {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
        buffer?.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    private func schedule(silence frames: Int) {
        guard let buffer = makeBuffer(frames: frames), let channels = buffer.floatChannelData else { return }
        for channel in 0..<2 {
            channels[channel].initialize(repeating: 0, count: frames)
        }
        schedule(buffer)
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        lock.withLock { queuedFrames += frames }
        node.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.queuedFrames = max(0, self.queuedFrames - frames) }
        }
        if !node.isPlaying { node.play() }
    }
}
