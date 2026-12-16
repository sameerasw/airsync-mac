//
//  CastCapture.swift
//  airsync-mac
//
//  Screen capture (ScreenCaptureKit) + H.264 encode (VideoToolbox) for casting the Mac screen to the phone.
//  Ported from Klink's klink-capture helper, in-process. Output is Annex B (SPS/PPS in front of every key frame).
//  NOT compiled by the author: build in Xcode and fix whatever it complains about.
//

import Foundation
import AppKit
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreAudio
import CoreVideo

struct CastEncoderConfig {
    var width = 1280
    var height = 720
    var fps = 30
    var bitrate = 4_000_000
    var keyIntervalMs = 2000
    var hevc = false
}

final class CastCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// (annexB data, isKeyFrame, isHEVC, width, height)
    var onFrame: ((Data, Bool, Bool, Int, Int) -> Void)?
    /// the capture ended on its own ("permission" or "source-gone") or the encoder died ("encoder")
    var onEnded: ((String) -> Void)?
    /// interleaved signed 16 bit little endian, 48 kHz, stereo (only while audio is switched on)
    var onAudio: ((Data) -> Void)?
    private var audioOn = false

    private let q = DispatchQueue(label: "airsync.cast.capture")   // all state below is touched on q only
    private var stream: SCStream?
    private var cfg = CastEncoderConfig()
    private var session: VTCompressionSession?
    private var sessionW = 0, sessionH = 0
    private var forceKey = true
    private var running = false
    private var lastBuffer: CVPixelBuffer?
    private var encodeErrors = 0

    /// size of the captured display in pixels (even numbers), valid after start() succeeded
    private(set) var sourcePixels = (w: 0, h: 0)

    static func hasPermission() -> Bool { CGPreflightScreenCaptureAccess() }

    /// True when this Mac has a HARDWARE H.265 encoder (an H.265 software encoder is too slow for a live screen).
    static let hevcHardwareOK: Bool = {
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: 640, height: 360, codecType: kCMVideoCodecType_HEVC,
                                            encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if let s = s { VTCompressionSessionInvalidate(s) }
        return st == noErr
    }()

    /// Live bitrate change (adaptive bitrate). Safe to call from any thread.
    func setBitrate(_ bps: Int) {
        q.async {
            self.cfg.bitrate = bps
            guard let v = self.session else { return }
            VTSessionSetProperty(v, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
            VTSessionSetProperty(v, key: kVTCompressionPropertyKey_DataRateLimits, value: [Double(bps) * 1.5 / 8.0, 1.0] as CFArray)
        }
    }

    /// Starts capturing `displayID` and encoding at `config`. `done(ok, why)` is called once the stream runs (or failed).
    func start(displayID: CGDirectDisplayID, config: CastEncoderConfig, done: @escaping (Bool, String?) -> Void) {
        cfg = CastEncoderConfig(width: max(16, config.width & ~1), height: max(16, config.height & ~1),
                                fps: min(60, max(1, config.fps)), bitrate: config.bitrate, keyIntervalMs: config.keyIntervalMs, hevc: config.hevc)
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
            guard let self = self else { return }
            guard let content = content else {
                done(false, CastCapture.hasPermission() ? "other" : "permission"); return
            }
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                done(false, "no-display"); return
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let c = SCStreamConfiguration()
            c.width = self.cfg.width
            c.height = self.cfg.height
            c.showsCursor = true
            c.queueDepth = 6
            c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.cfg.fps))
            if #available(macOS 13.0, *) { c.capturesAudio = true; c.sampleRate = 48000; c.channelCount = 2; c.excludesCurrentProcessAudio = true }
            let s = SCStream(filter: filter, configuration: c, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q)
            } catch {
                done(false, "other"); return
            }
            if #available(macOS 13.0, *) { try? s.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.q) }   // no sound is not a failed cast
            self.q.async {
                self.forceKey = true
                self.running = true
            }
            self.stream = s
            s.startCapture { err in
                if err != nil {
                    self.q.async { self.running = false }
                    done(false, CastCapture.hasPermission() ? "other" : "permission")
                } else {
                    done(true, nil)
                }
            }
        }
    }

    func setAudio(_ on: Bool) { q.async { self.audioOn = on } }

    /// Live change of size / fps / bitrate without ending the cast. The next frame is a key frame.
    func reconfigure(width: Int, height: Int, fps: Int, bitrate: Int) {
        q.async {
            self.cfg.width = max(16, width & ~1); self.cfg.height = max(16, height & ~1)
            self.cfg.fps = min(60, max(1, fps)); self.cfg.bitrate = bitrate
            if let v = self.session { VTCompressionSessionInvalidate(v) }
            self.session = nil          // rebuilt at the new size / rate on the next picture
            self.lastBuffer = nil
            self.forceKey = true
            guard let s = self.stream else { return }
            let c = SCStreamConfiguration()
            c.width = self.cfg.width; c.height = self.cfg.height; c.showsCursor = true; c.queueDepth = 6
            c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.cfg.fps))
            if #available(macOS 13.0, *) { c.capturesAudio = true; c.sampleRate = 48000; c.channelCount = 2; c.excludesCurrentProcessAudio = true }
            s.updateConfiguration(c) { _ in }
        }
    }

    func requestKeyFrame() {
        q.async {
            guard self.running else { return }
            self.forceKey = true
            // ScreenCaptureKit sends nothing while the picture is still: re-encode the last picture if no new one arrives.
            self.q.asyncAfter(deadline: .now() + 0.12) {
                if self.running, self.forceKey, let pb = self.lastBuffer {
                    self.encode(pb, pts: CMClockGetTime(CMClockGetHostTimeClock()),
                                dur: CMTime(value: 1, timescale: CMTimeScale(self.cfg.fps)))
                }
            }
        }
    }

    func stop() {
        q.sync {
            running = false
            lastBuffer = nil
            if let v = session { VTCompressionSessionInvalidate(v) }
            session = nil
        }
        let s = stream
        stream = nil
        s?.stopCapture { _ in }
    }

    // MARK: SCStreamDelegate / SCStreamOutput

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let code = (error as NSError).code
        q.async { self.running = false }
        onEnded?(code == -3801 ? "permission" : "source-gone")
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        if #available(macOS 13.0, *), type == .audio { if audioOn, running { sendPCM(sb) }; return }
        guard type == .screen, running, CMSampleBufferIsValid(sb) else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let st = atts.first?[.status] as? Int, st == SCFrameStatus.complete.rawValue,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lastBuffer = pb
        encode(pb, pts: CMSampleBufferGetPresentationTimeStamp(sb), dur: CMSampleBufferGetDuration(sb))
    }

    // ScreenCaptureKit gives Float32 (planar or interleaved); the wire is s16le interleaved stereo.
    private func sendPCM(_ sb: CMSampleBuffer) {
        guard CMSampleBufferIsValid(sb), CMSampleBufferDataIsReady(sb), let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee, asbd.mFormatID == kAudioFormatLinearPCM else { return }
        var need = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &need, bufferListOut: nil, bufferListSize: 0,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil) == noErr, need > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: need, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var bb: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: need,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &bb) == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(abl)
        let frames = CMSampleBufferGetNumSamples(sb), chans = Int(asbd.mChannelsPerFrame)
        guard frames > 0, chans >= 1, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32 else { return }
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var out = Data(count: frames * 4)
        out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
            let d = o.bindMemory(to: Int16.self)
            func s16(_ v: Float) -> Int16 { let c = max(-1, min(1, v)); return Int16(littleEndian: Int16(c < 0 ? c * 32768 : c * 32767)) }
            for i in 0..<frames {
                var l: Float = 0, r: Float = 0
                if planar, bufs.count >= 1, let p0 = bufs[0].mData?.assumingMemoryBound(to: Float.self) {
                    l = p0[i]; r = l
                    if bufs.count >= 2, let p1 = bufs[1].mData?.assumingMemoryBound(to: Float.self) { r = p1[i] }
                } else if !planar, bufs.count >= 1, let p = bufs[0].mData?.assumingMemoryBound(to: Float.self) {
                    l = p[i * chans]; r = chans > 1 ? p[i * chans + 1] : l
                }
                d[i * 2] = s16(l); d[i * 2 + 1] = s16(r)
            }
        }
        onAudio?(out)
    }

    // MARK: encoder

    private func makeSession(_ w: Int, _ h: Int) -> Bool {
        if let v = session { VTCompressionSessionInvalidate(v) }
        session = nil
        let specs: [CFDictionary] = [
            [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
             kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
            [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
        ]
        let hevc = cfg.hevc
        var s: VTCompressionSession?
        for spec in specs {
            s = nil
            let st = VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h),
                                                codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if st == noErr, s != nil { break }
            s = nil
        }
        guard let v = s else { return false }
        func set(_ k: CFString, _ val: CFTypeRef) { VTSessionSetProperty(v, key: k, value: val) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_ProfileLevel, hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AverageBitRate, cfg.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_DataRateLimits, [Double(cfg.bitrate) * 1.5 / 8.0, 1.0] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, cfg.fps as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, Double(cfg.keyIntervalMs) / 1000.0 as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, max(1, cfg.fps * cfg.keyIntervalMs / 1000) as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(v)
        session = v; sessionW = w; sessionH = h
        return true
    }

    private func encode(_ pb: CVPixelBuffer, pts: CMTime, dur: CMTime) {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if session == nil || w != sessionW || h != sessionH {
            if !makeSession(w, h) { fail(); return }
            forceKey = true
        }
        guard let v = session else { return }
        var props: CFDictionary?
        if forceKey { props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary; forceKey = false }
        let st = VTCompressionSessionEncodeFrame(v, imageBuffer: pb, presentationTimeStamp: pts, duration: dur,
                                                 frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, out in
            guard let self = self else { return }
            if status != noErr {
                self.q.async {
                    self.forceKey = true
                    self.encodeErrors += 1
                    if self.encodeErrors >= 3 { self.encodeErrors = 0; self.fail() }
                }
                return
            }
            guard let out = out, let (data, isKey) = CastCapture.annexB(out, hevc: self.cfg.hevc) else { return }
            self.q.async { self.encodeErrors = 0 }
            self.onFrame?(data, isKey, self.cfg.hevc, w, h)
        }
        if st != noErr { fail() }
    }

    private func fail() {
        running = false
        if let v = session { VTCompressionSessionInvalidate(v) }
        session = nil
        onEnded?("encoder")
    }

    /// VideoToolbox gives length-prefixed NAL units; the phone's MediaCodec wants Annex B start codes, with SPS/PPS before every key frame.
    static func annexB(_ sb: CMSampleBuffer, hevc: Bool) -> (Data, Bool)? {
        guard let fd = CMSampleBufferGetFormatDescription(sb), let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var key = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
           let a = atts.first, let notSync = a[kCMSampleAttachmentKey_NotSync] as? Bool, notSync { key = false }
        let sc: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        var nalLen: Int32 = 0
        var count = 0
        if hevc {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLen)
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLen)
        }
        if key {
            for i in 0..<count {
                var p: UnsafePointer<UInt8>?
                var sz = 0
                let st: OSStatus = hevc
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &sz,
                                                                         parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &sz,
                                                                         parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if st == noErr, let p = p { out.append(contentsOf: sc); out.append(p, count: sz) }
            }
        }
        var total = 0
        var ptr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
              let base = ptr, nalLen >= 1 else { return nil }
        let n = Int(nalLen)
        var off = 0
        while off + n <= total {
            var len = 0
            for k in 0..<n { len = (len << 8) | Int(UInt8(bitPattern: base[off + k])) }
            off += n
            if len <= 0 || off + len > total { break }
            out.append(contentsOf: sc)
            out.append(UnsafeRawPointer(base + off).assumingMemoryBound(to: UInt8.self), count: len)
            off += len
        }
        return out.isEmpty ? nil : (out, key)
    }
}
