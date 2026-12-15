//
//  ScrcpyVideoDecoder.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import Foundation
import VideoToolbox
import CoreMedia

nonisolated final class ScrcpyFrameHub: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    private var observer: (owner: ObjectIdentifier, notify: @Sendable () -> Void)?

    var latest: CVPixelBuffer? {
        lock.withLock { buffer }
    }

    func push(_ newBuffer: CVPixelBuffer) {
        let notify = lock.withLock {
            buffer = newBuffer
            return observer?.notify
        }
        notify?()
    }

    func clear() {
        lock.withLock { buffer = nil }
    }

    func observe(_ owner: AnyObject, notify: @escaping @Sendable () -> Void) {
        let id = ObjectIdentifier(owner)
        lock.withLock { observer = (id, notify) }
        notify()
    }

    func removeObserver(_ owner: AnyObject) {
        let id = ObjectIdentifier(owner)
        lock.withLock {
            if observer?.owner == id { observer = nil }
        }
    }
}

nonisolated final class ScrcpyVideoDecoder: @unchecked Sendable {
    private let onFrame: @Sendable (CVPixelBuffer) -> Void
    private let onKeyframeNeeded: @Sendable () -> Void

    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var lastKeyframeRequest = DispatchTime(uptimeNanoseconds: 0)
    private let failureLock = NSLock()
    private var hasFailed = false

    init(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onKeyframeNeeded: @escaping @Sendable () -> Void) {
        self.onFrame = onFrame
        self.onKeyframeNeeded = onKeyframeNeeded
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    func decode(_ data: Data, isConfig: Bool) {
        if isConfig {
            configure(with: data)
            return
        }

        if failureLock.withLock({ let failed = hasFailed; hasFailed = false; return failed }) {
            recover()
        }
        if session == nil { createSession() }
        guard let session, let sample = makeSampleBuffer(from: data) else { return }

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status == noErr, let imageBuffer {
                self.onFrame(imageBuffer)
            } else if status != noErr {
                self.failureLock.withLock { self.hasFailed = true }
            }
        }

        if status != noErr { recover() }
    }

    private func recover() {
        invalidate()
        guard DispatchTime.now() > lastKeyframeRequest + 1 else { return }
        lastKeyframeRequest = .now()
        onKeyframeNeeded()
    }

    static func nalUnits(in bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var units: [Range<Int>] = []
        var start: Int?
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index + 2] > 1 {
                index += 3
            } else if bytes[index] == 0 && bytes[index + 1] == 0 && bytes[index + 2] == 1 {
                if let start {
                    let end = index > start && bytes[index - 1] == 0 ? index - 1 : index
                    units.append(start..<end)
                }
                index += 3
                start = index
            } else {
                index += 1
            }
        }
        if let start, start < bytes.count {
            units.append(start..<bytes.count)
        }
        return units
    }

    private func configure(with data: Data) {
        let parameterSets = data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return Self.nalUnits(in: bytes).filter { !$0.isEmpty }.map { [UInt8](bytes[$0]) }
        }
        guard !parameterSets.isEmpty else { return }

        let storage = parameterSets.map { set in
            let pointer = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            pointer.initialize(from: set, count: set.count)
            return pointer
        }
        defer { storage.forEach { $0.deallocate() } }

        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: parameterSets.count,
            parameterSetPointers: storage.map { UnsafePointer($0) },
            parameterSetSizes: parameterSets.map(\.count),
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            print("[ScrcpyVideoDecoder] Failed to create format description: \(status)")
            return
        }

        if let formatDescription, session != nil, CMFormatDescriptionEqual(formatDescription, otherFormatDescription: description) {
            return
        }
        invalidate()
        formatDescription = description
        createSession()
    }

    private func createSession() {
        guard let formatDescription else { return }
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            print("[ScrcpyVideoDecoder] Failed to create decompression session: \(status)")
            return
        }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    }

    private func makeSampleBuffer(from data: Data) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        var length = 0

        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            let units = Self.nalUnits(in: bytes).filter { !$0.isEmpty }
            length = units.reduce(0) { $0 + 4 + $1.count }
            guard length > 0, let source = bytes.baseAddress else { return }

            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                dataLength: length, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
            ) == noErr, let block else { return }

            var offset = 0
            for unit in units {
                var size = UInt32(unit.count).bigEndian
                CMBlockBufferReplaceDataBytes(with: &size, blockBuffer: block, offsetIntoDestination: offset, dataLength: 4)
                CMBlockBufferReplaceDataBytes(with: source + unit.lowerBound, blockBuffer: block, offsetIntoDestination: offset + 4, dataLength: unit.count)
                offset += 4 + unit.count
            }
        }

        guard let block else { return nil }
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: [length], sampleBufferOut: &sample
        )
        return sample
    }
}
