//
//  MetalVideoView.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import SwiftUI
import MetalKit
import CoreVideo

struct MetalVideoView: NSViewRepresentable {
    @ObservedObject var streamClient: ScrcpyStreamClient
    
    func makeNSView(context: Context) -> MTKView {
        let mtkView = ScrcpyMTKView()
        mtkView.device = MTLCreateSystemDefaultDevice()
        mtkView.framebufferOnly = true
        mtkView.isPaused = true
        mtkView.enableSetNeedsDisplay = false
        mtkView.colorPixelFormat = .bgra8Unorm
        
        // Pass stream client to view for coordinate mapping
        mtkView.streamClient = streamClient
        
        if let device = mtkView.device {
            context.coordinator.setupMetal(device: device)
        }
        context.coordinator.attach(to: mtkView, frames: streamClient.frames)
        
        return mtkView
    }
    
    class ScrcpyMTKView: MTKView {
        var streamClient: ScrcpyStreamClient?
        
        private var isPinching = false
        private var isDragHandedOff = false
        private var heldKeys: [UInt8] = []
        private var keyObserver: NSObjectProtocol?

        private var usesDirectKeyboard: Bool { UserDefaults.standard.directKeyInput }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyObserver {
                NotificationCenter.default.removeObserver(keyObserver)
                self.keyObserver = nil
            }
            guard let window else { return }
            keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseKeys() }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.window?.makeFirstResponder(self)
            }
        }

        override func resignFirstResponder() -> Bool {
            releaseKeys()
            return super.resignFirstResponder()
        }

        private func releaseKeys() {
            guard usesDirectKeyboard else { return }
            heldKeys = []
            ScrcpyControlClient.shared.sendKeyboardReport(modifiers: 0, keys: [])
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            isDragHandedOff = false
            isPinching = event.modifierFlags.contains(.option)
            sendTouchEvent(action: 0, event: event)
        }
        override func mouseUp(with event: NSEvent) {
            if !isDragHandedOff { sendTouchEvent(action: 1, event: event) }
            isDragHandedOff = false
            isPinching = false
            MediaDragCoordinator.shared.clear()
        }
        override func mouseDragged(with event: NSEvent) {
            guard !isDragHandedOff else { return }
            let point = convert(event.locationInWindow, from: nil)
            if !bounds.contains(point), MediaDragCoordinator.shared.beginDrag(from: self, event: event) {
                sendTouchEvent(action: 1, event: event)
                isDragHandedOff = true
                return
            }
            sendTouchEvent(action: 2, event: event)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.type == .keyDown,
                  window?.firstResponder === self,
                  event.modifierFlags.contains(.command),
                  !event.modifierFlags.contains(.control),
                  !Self.macShortcutKeys.contains(event.keyCode) else {
                return super.performKeyEquivalent(with: event)
            }
            if !runShortcut(event) { tapCombination(event) }
            return true
        }

        private static let macShortcutKeys: Set<UInt16> = [12, 13, 46, 43, 48, 49, 50, 11]

        private func runShortcut(_ event: NSEvent) -> Bool {
            let shift = event.modifierFlags.contains(.shift)
            let control = ScrcpyControlClient.shared

            switch event.keyCode {
            case 31: ScrcpyServerManager.shared.setScreenOff(!shift)
            case 4: control.tapKey(3)
            case 51: control.tapKey(4)
            case 1: control.tapKey(187)
            case 35: control.tapKey(26)
            case 126: control.tapKey(24)
            case 125: control.tapKey(25)
            case 15: control.rotateDevice()
            case 45: shift ? control.collapsePanels() : control.expandNotifications()
            case 9:
                guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }
                control.setClipboard(text, paste: true)
            default:
                return false
            }
            return true
        }

        private func tapCombination(_ event: NSEvent) {
            let swap = UserDefaults.standard.swapCmdAndCtrl
            if usesDirectKeyboard {
                guard let usage = hidUsage(for: event.keyCode) else { return }
                let held = modifierBits(event.modifierFlags)
                ScrcpyControlClient.shared.sendKeyboardReport(modifiers: held | (swap ? 0x01 : 0x08), keys: heldKeys + [usage])
                ScrcpyControlClient.shared.sendKeyboardReport(modifiers: held, keys: heldKeys)
            } else if let keycode = androidKeycode(for: event.keyCode) {
                let meta = metaState(event.modifierFlags)
                ScrcpyControlClient.shared.sendKeyEvent(action: 0, keycode: keycode, metaState: meta)
                ScrcpyControlClient.shared.sendKeyEvent(action: 1, keycode: keycode, metaState: meta)
            }
        }

        private func modifierBits(_ flags: NSEvent.ModifierFlags) -> UInt8 {
            var bits: UInt8 = 0
            if flags.contains(.control) { bits |= UserDefaults.standard.swapCmdAndCtrl ? 0x08 : 0x01 }
            if flags.contains(.shift) { bits |= 0x02 }
            if flags.contains(.option) { bits |= 0x04 }
            return bits
        }

        private func metaState(_ flags: NSEvent.ModifierFlags) -> UInt32 {
            let swap = UserDefaults.standard.swapCmdAndCtrl
            var state: UInt32 = 0
            if flags.contains(.shift) { state |= 0x01 }
            if flags.contains(.option) { state |= 0x02 }
            if flags.contains(.capsLock) { state |= 0x100000 }
            if flags.contains(.control) { state |= swap ? 0x10000 : 0x1000 }
            if flags.contains(.command) { state |= swap ? 0x1000 : 0x10000 }
            return state
        }

        override func flagsChanged(with event: NSEvent) {
            guard usesDirectKeyboard else {
                super.flagsChanged(with: event)
                return
            }
            var keys = heldKeys
            if event.keyCode == 57 { keys.append(0x39) }
            ScrcpyControlClient.shared.sendKeyboardReport(modifiers: modifierBits(event.modifierFlags), keys: keys)
            if event.keyCode == 57 {
                ScrcpyControlClient.shared.sendKeyboardReport(modifiers: modifierBits(event.modifierFlags), keys: heldKeys)
            }
        }

        // Keyboard event handling
        override func keyDown(with event: NSEvent) {
            if usesDirectKeyboard, let usage = hidUsage(for: event.keyCode) {
                guard !event.isARepeat else { return }
                heldKeys.append(usage)
                ScrcpyControlClient.shared.sendKeyboardReport(modifiers: modifierBits(event.modifierFlags), keys: heldKeys)
            } else if let keycode = androidKeycode(for: event.keyCode) {
                ScrcpyControlClient.shared.sendKeyEvent(action: 0, keycode: keycode, metaState: metaState(event.modifierFlags))
            } else {
                super.keyDown(with: event)
            }
        }

        override func keyUp(with event: NSEvent) {
            if usesDirectKeyboard, let usage = hidUsage(for: event.keyCode) {
                heldKeys.removeAll { $0 == usage }
                ScrcpyControlClient.shared.sendKeyboardReport(modifiers: modifierBits(event.modifierFlags), keys: heldKeys)
            } else if let keycode = androidKeycode(for: event.keyCode) {
                ScrcpyControlClient.shared.sendKeyEvent(action: 1, keycode: keycode, metaState: metaState(event.modifierFlags))
            } else {
                super.keyUp(with: event)
            }
        }

        private func hidUsage(for macKeycode: UInt16) -> UInt8? {
            switch macKeycode {
            case 36: return 0x28
            case 53: return 0x29
            case 51: return 0x2A
            case 48: return 0x2B
            case 49: return 0x2C
            case 117: return 0x4C
            case 115: return 0x4A
            case 119: return 0x4D
            case 116: return 0x4B
            case 121: return 0x4E
            case 124: return 0x4F
            case 123: return 0x50
            case 125: return 0x51
            case 126: return 0x52
            case 10: return 0x64
            default: break
            }
            guard let keycode = androidKeycode(for: macKeycode) else { return nil }
            switch keycode {
            case 29...54: return UInt8(keycode - 29 + 0x04)
            case 8...16: return UInt8(keycode - 8 + 0x1E)
            case 7: return 0x27
            case 69: return 0x2D
            case 81: return 0x2E
            case 71: return 0x2F
            case 72: return 0x30
            case 73: return 0x31
            case 74: return 0x33
            case 75: return 0x34
            case 68: return 0x35
            case 55: return 0x36
            case 56: return 0x37
            case 76: return 0x38
            default: return nil
            }
        }

        private func androidKeycode(for macKeycode: UInt16) -> UInt32? {
            let swap = UserDefaults.standard.swapCmdAndCtrl
            switch macKeycode {
            // Modifiers
            case 59: return swap ? 117 : 113 // Left Control
            case 55: return swap ? 113 : 117 // Left Command/Meta
            case 58: return 57               // Left Option/Alt
            case 56: return 59               // Left Shift
            case 62: return swap ? 118 : 114 // Right Control
            case 54: return swap ? 114 : 118 // Right Command/Meta
            case 61: return 58               // Right Option/Alt
            case 60: return 60               // Right Shift
            
            // Letters
            case 0: return 29  // A
            case 11: return 30 // B
            case 8: return 31  // C
            case 2: return 32  // D
            case 14: return 33 // E
            case 3: return 34  // F
            case 5: return 35  // G
            case 4: return 36  // H
            case 34: return 37 // I
            case 38: return 38 // J
            case 40: return 39 // K
            case 37: return 40 // L
            case 46: return 41 // M
            case 45: return 42 // N
            case 31: return 43 // O
            case 35: return 44 // P
            case 12: return 45 // Q
            case 15: return 46 // R
            case 1: return 47  // S
            case 17: return 48 // T
            case 32: return 49 // U
            case 9: return 50  // V
            case 13: return 51 // W
            case 7: return 52  // X
            case 16: return 53 // Y
            case 6: return 54  // Z
            
            // Numbers
            case 29: return 7  // 0
            case 18: return 8  // 1
            case 19: return 9  // 2
            case 20: return 10 // 3
            case 21: return 11 // 4
            case 23: return 12 // 5
            case 22: return 13 // 6
            case 26: return 14 // 7
            case 28: return 15 // 8
            case 25: return 16 // 9
            
            // Special / Navigation
            case 36: return 66  // Enter
            case 51: return 67  // Delete (Backspace)
            case 53: return 111 // Escape
            case 48: return 61  // Tab
            case 49: return 62  // Space
            case 123: return 21 // Left
            case 124: return 22 // Right
            case 126: return 19 // Up
            case 125: return 20 // Down
            
            // Additional symbols
            case 24: return 81  // Plus/Equal
            case 27: return 69  // Minus
            case 33: return 71  // Left Bracket
            case 30: return 72  // Right Bracket
            case 42: return 73  // Backslash
            case 41: return 74  // Semicolon
            case 39: return 75  // Apostrophe
            case 43: return 55  // Comma
            case 47: return 56  // Period
            case 44: return 76  // Slash
            case 50: return 68  // Grave (Backtick)
            
            default: return nil
            }
        }
        
        private var rightClickTimer: Timer?
        private var rightClickDidTriggerHome = false
        
        private func sendHomeButton() {
            ScrcpyControlClient.shared.sendKeyEvent(action: 0, keycode: 3)
            ScrcpyControlClient.shared.sendKeyEvent(action: 1, keycode: 3)
        }
        
        // Secondary click: long press sends Home (3), short press sends Back (4)
        override func rightMouseDown(with event: NSEvent) {
            rightClickDidTriggerHome = false
            rightClickTimer?.invalidate()
            rightClickTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                self?.rightClickDidTriggerHome = true
                self?.sendHomeButton()
            }
        }
        
        override func rightMouseUp(with event: NSEvent) {
            rightClickTimer?.invalidate()
            rightClickTimer = nil
            if !rightClickDidTriggerHome {
                ScrcpyControlClient.shared.sendKeyEvent(action: 0, keycode: 4)
                ScrcpyControlClient.shared.sendKeyEvent(action: 1, keycode: 4)
            }
        }
        
        // Middle click sends Home (3)
        override func otherMouseDown(with event: NSEvent) {
            if event.buttonNumber == 2 {
                sendHomeButton()
            } else {
                super.otherMouseDown(with: event)
            }
        }
        
        override func scrollWheel(with event: NSEvent) {
            guard let client = streamClient, client.videoWidth > 0, client.videoHeight > 0 else { return }
            
            let point = convert(event.locationInWindow, from: nil)
            
            // Coordinate mapping: NSView (flipped Y) to Android (0,0 is top-left)
            let x = Int32(max(0, min(1.0, point.x / bounds.width)) * Double(client.videoWidth))
            let y = Int32(max(0, min(1.0, 1.0 - (point.y / bounds.height))) * Double(client.videoHeight))
            
            // For scrcpy scroll events, positive scrolls left/up, negative scrolls right/down.
            // On macOS:
            // - scrollingDeltaY is positive when scrolling up (moving page down)
            // - scrollingDeltaX is positive when scrolling left (moving page right)
            // We pass the delta values directly so Android handles continuous/precise scrolling smoothly.
            let scrollX = Float(event.scrollingDeltaX)
            let scrollY = Float(event.scrollingDeltaY)
            
            ScrcpyControlClient.shared.sendScrollEvent(
                x: x,
                y: y,
                width: UInt16(client.videoWidth),
                height: UInt16(client.videoHeight),
                scrollX: scrollX,
                scrollY: scrollY
            )
        }
        
        private func sendTouchEvent(action: UInt8, event: NSEvent) {
            guard let client = streamClient, client.videoWidth > 0, client.videoHeight > 0 else { return }
            
            let point = convert(event.locationInWindow, from: nil)
            
            // Coordinate mapping: NSView (flipped Y) to Android (0,0 is top-left)
            let x = UInt32(max(0, min(1.0, point.x / bounds.width)) * Double(client.videoWidth))
            let y = UInt32(max(0, min(1.0, 1.0 - (point.y / bounds.height))) * Double(client.videoHeight))
            
            let width = UInt16(client.videoWidth)
            let height = UInt16(client.videoHeight)
            guard isPinching else {
                ScrcpyControlClient.shared.sendTouchEvent(action: action, x: x, y: y, width: width, height: height)
                return
            }

            let mirroredX = client.videoWidth - min(x, client.videoWidth)
            let mirroredY = client.videoHeight - min(y, client.videoHeight)
            ScrcpyControlClient.shared.sendTouchEvent(action: action, x: x, y: y, width: width, height: height, pointerId: ScrcpyControlClient.firstFinger)
            ScrcpyControlClient.shared.sendTouchEvent(action: action, x: mirroredX, y: mirroredY, width: width, height: height, pointerId: ScrcpyControlClient.secondFinger)
        }
        
        override var acceptsFirstResponder: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            UserDefaults.standard.bool(forKey: MirrorDockController.hoverInteractionsKey)
        }
    }
    
    func updateNSView(_ nsView: MTKView, context: Context) {}

    static func dismantleNSView(_ nsView: MTKView, coordinator: Coordinator) {
        coordinator.detach()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator: NSObject, MTKViewDelegate {
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var textureCache: CVMetalTextureCache?

        private weak var view: MTKView?
        private var frames: ScrcpyFrameHub?
        private var occlusionObserver: NSObjectProtocol?
        private let redraw = RedrawScheduler()

        func setupMetal(device: MTLDevice) {
            commandQueue = device.makeCommandQueue()

            let library = device.makeDefaultLibrary()
            let pipelineDescriptor = MTLRenderPipelineDescriptor()
            pipelineDescriptor.vertexFunction = library?.makeFunction(name: "video_vertex")
            pipelineDescriptor.fragmentFunction = library?.makeFunction(name: "video_fragment")
            pipelineDescriptor.colorAttachments[0].pixelFormat = .bgra8Unorm

            do {
                pipelineState = try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
            } catch {
                print("[MetalVideoView] Pipeline error: \(error)")
            }

            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
        }

        func attach(to view: MTKView, frames: ScrcpyFrameHub) {
            self.view = view
            self.frames = frames
            view.delegate = self

            redraw.action = { [weak view] in view?.draw() }
            let redraw = self.redraw
            frames.observe(self) { redraw.schedule() }

            occlusionObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { _ in
                redraw.schedule()
            }
        }

        func detach() {
            frames?.removeObserver(self)
            if let occlusionObserver {
                NotificationCenter.default.removeObserver(occlusionObserver)
            }
            occlusionObserver = nil
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            redraw.schedule()
        }

        func draw(in view: MTKView) {
            guard view.window?.occlusionState.contains(.visible) == true,
                  let buffer = frames?.latest,
                  let commandQueue, let pipelineState, let textureCache,
                  let luma = texture(from: buffer, plane: 0, format: .r8Unorm, cache: textureCache),
                  let chroma = texture(from: buffer, plane: 1, format: .rg8Unorm, cache: textureCache),
                  let drawable = view.currentDrawable,
                  let renderPassDescriptor = view.currentRenderPassDescriptor,
                  let commandBuffer = commandQueue.makeCommandBuffer(),
                  let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else { return }

            var isBT601 = isBT601(buffer)
            encoder.setRenderPipelineState(pipelineState)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(luma), index: 0)
            encoder.setFragmentTexture(CVMetalTextureGetTexture(chroma), index: 1)
            encoder.setFragmentBytes(&isBT601, length: MemoryLayout<Bool>.size, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()

            nonisolated(unsafe) let retained = [luma, chroma]
            commandBuffer.addCompletedHandler { @Sendable _ in _ = retained }
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private func texture(from buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat, cache: CVMetalTextureCache) -> CVMetalTexture? {
            var texture: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, buffer, nil, format,
                CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
                plane, &texture
            )
            return texture
        }

        private func isBT601(_ buffer: CVPixelBuffer) -> Bool {
            guard let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) else { return false }
            return CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        }
    }
}

private nonisolated final class RedrawScheduler: @unchecked Sendable {
    @MainActor var action: (() -> Void)?
    private let lock = NSLock()
    private var isPending = false

    func schedule() {
        let shouldDispatch = lock.withLock {
            defer { isPending = true }
            return !isPending
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async {
            self.lock.withLock { self.isPending = false }
            self.action?()
        }
    }
}
