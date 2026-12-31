import CoreMediaIO
import Foundation
import os

private let log = AppLog(category: "camera")

/// The app's side of the camera extension, through the CoreMediaIO hardware API: the extension's
/// provider (its cameras property), a camera by its UID, the camera's sink stream the app feeds, and
/// the camera's clients property.
enum CameraExtensionLink {
    static func address(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
    }

    /// The object ids `selector` lists on `object`.
    static func objects(of object: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var address = address(CMIOObjectPropertySelector(selector))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }

        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    static func uint32(of object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> UInt32? {
        var address = address(selector)
        var value: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &value)
        return status == noErr ? value : nil
    }

    static func string(of object: CMIOObjectID, _ selector: CMIOObjectPropertySelector) -> String? {
        var address = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              size == UInt32(MemoryLayout<CFString>.size)
        else {
            return nil
        }

        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &used, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    /// The extension's provider: the plug-in whose manufacturer is the extension's.
    static func provider() -> CMIOObjectID? {
        objects(of: CMIOObjectID(kCMIOObjectSystemObject), kCMIOObjectPropertyOwnedObjects).first { object in
            uint32(of: object, CMIOObjectPropertySelector(kCMIOObjectPropertyClass)) == CMIOClassID(kCMIOPlugInClassID)
                && string(of: object, CMIOObjectPropertySelector(kCMIOObjectPropertyManufacturer)) == PhoneCameraShared.manufacturer
        }
    }

    /// Asks the extension to publish exactly `cameras`.
    static func publish(_ cameras: [PhoneCameraShared.Camera], provider: CMIOObjectID) throws {
        let json = String(decoding: try JSONEncoder().encode(cameras), as: UTF8.self) as CFString
        var address = address(PhoneCameraShared.camerasSelector)
        var value: Unmanaged<CFString>? = Unmanaged.passUnretained(json)
        let status = CMIOObjectSetPropertyData(provider, &address, 0, nil, UInt32(MemoryLayout<CFString>.size), &value)
        guard status == noErr else { throw CameraLinkError.status("setting the cameras", status) }
    }

    /// The camera whose UID is `uid`, once the extension published it.
    static func device(uid: String) -> CMIODeviceID? {
        objects(of: CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).first { device in
            string(of: device, CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)) == uid
        }
    }

    /// The camera's sink stream: its output stream (direction 0), which the app feeds.
    static func sinkStream(of device: CMIODeviceID) -> CMIOStreamID? {
        objects(of: device, kCMIODevicePropertyStreams).first { stream in
            uint32(of: stream, CMIOObjectPropertySelector(kCMIOStreamPropertyDirection)) == 0
        }
    }

    static func camera(uid: String) -> (any PublishedCamera)? {
        guard let device = device(uid: uid), let stream = sinkStream(of: device) else { return nil }
        return ExtensionCamera(device: device, stream: stream)
    }

    /// CoreMediaIO retains the queue and the block until that exact block is removed. Calling the
    /// imported functions directly bridges the Swift closure to a new block on each call.
    static func observe(
        _ object: CMIOObjectID, selector: CMIOObjectPropertySelector, on queue: DispatchQueue,
        handler: @escaping () -> Void
    ) throws -> () -> Void {
        typealias Listener = @convention(block) (UInt32, UnsafePointer<CMIOObjectPropertyAddress>?) -> Void
        typealias Register = @convention(c) (CMIOObjectID, UnsafePointer<CMIOObjectPropertyAddress>?, DispatchQueue?, Listener?) -> OSStatus
        let add: Register = CMIOObjectAddPropertyListenerBlock
        let remove: Register = CMIOObjectRemovePropertyListenerBlock
        let listener: Listener = { _, _ in handler() }

        var property = address(selector)
        let status = add(object, &property, queue, listener)
        guard status == noErr else { throw CameraLinkError.status("observing camera clients", status) }

        return {
            var property = address(selector)
            let status = remove(object, &property, queue, listener)
            if status != noErr {
                log.error("camera listener not removed: status \(status)")
            }
        }
    }
}

/// A camera can be listed and observed without opening its feed.
protocol PublishedCamera: Sendable {
    var clientsStreaming: Bool { get }
    func observeClients(on queue: DispatchQueue, handler: @escaping () -> Void) throws -> () -> Void
    func openFeed(on queue: DispatchQueue) throws -> any CameraFeed
}

protocol CameraFeed {
    func enqueue(_ sample: CMSampleBuffer)
    func stop()
}

private struct ExtensionCamera: PublishedCamera {
    let device: CMIODeviceID
    let stream: CMIOStreamID

    var clientsStreaming: Bool {
        CameraExtensionLink.string(of: device, PhoneCameraShared.clientsSelector) == "1"
    }

    func observeClients(on queue: DispatchQueue, handler: @escaping () -> Void) throws -> () -> Void {
        try CameraExtensionLink.observe(device, selector: PhoneCameraShared.clientsSelector, on: queue, handler: handler)
    }

    func openFeed(on outputQueue: DispatchQueue) throws -> any CameraFeed {
        var copied: Unmanaged<CMSimpleQueue>?
        let status = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &copied)
        guard status == noErr, let copied else { throw CameraLinkError.status("opening the feed", status) }
        let queue = copied.takeRetainedValue()

        let started = CMIODeviceStartStream(device, stream)
        guard started == noErr else { throw CameraLinkError.status("starting the feed", started) }
        return SinkFeed(queue: queue, outputQueue: outputQueue) { CMIODeviceStopStream(device, stream) }
    }
}

/// The app's feed into a camera's sink stream. Only CoreMediaIO dequeues while the stream runs.
final class SinkFeed: CameraFeed, @unchecked Sendable {
    private let queue: CMSimpleQueue
    private let outputQueue: DispatchQueue
    private var stopStream: (() -> OSStatus)?
    private var pending: CMSampleBuffer?

    init(queue: CMSimpleQueue, outputQueue: DispatchQueue, stopStream: @escaping () -> OSStatus) {
        self.queue = queue
        self.outputQueue = outputQueue
        self.stopStream = stopStream
    }

    deinit {
        stop()
    }

    func enqueue(_ sample: CMSampleBuffer) {
        guard stopStream != nil else { return }
        let retryScheduled = pending != nil
        pending = sample
        if !retryScheduled {
            flush()
        }
    }

    /// Keep only the newest waiting frame. A still image may be sent just once, so retry it even
    /// if no other frame arrives.
    private func flush() {
        guard let pending else { return }
        if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) {
            let interval = 1.0 / Double(PhoneCameraShared.framesPerSecond)
            outputQueue.asyncAfter(deadline: .now() + interval) { [weak self] in self?.flush() }
            return
        }

        let element = Unmanaged.passRetained(pending).toOpaque()
        let status = CMSimpleQueueEnqueue(queue, element: element)
        self.pending = nil
        if status != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
            log.error("camera frame not queued: status \(status)")
        }
    }

    func stop() {
        guard let stopStream else { return }
        self.stopStream = nil
        pending = nil
        let status = stopStream()
        guard status == noErr else {
            log.error("camera feed not stopped: status \(status)")
            return
        }

        while let remaining = CMSimpleQueueDequeue(queue) {
            Unmanaged<CMSampleBuffer>.fromOpaque(remaining).release()
        }
    }
}

enum CameraLinkError: LocalizedError {
    case status(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case let .status(what, status): "\(what) failed (\(status))"
        }
    }
}
