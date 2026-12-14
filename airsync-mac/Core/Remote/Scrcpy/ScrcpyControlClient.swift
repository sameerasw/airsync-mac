//
//  ScrcpyControlClient.swift
//  AirSync
//
//  Created by Sameera Wijerathna on 2026-04-01.
//

import Foundation
import Network

nonisolated final class ScrcpyControlClient: @unchecked Sendable {
    static let shared = ScrcpyControlClient()

    private var connection: NWConnection?
    private let queue = DispatchQueue(label: "com.sameerasw.airsync.scrcpy.control", qos: .userInteractive)

    func connect(port: UInt16) {
        queue.async {
            guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return }
            self.connection?.cancel()
            let connection = NWConnection(host: "127.0.0.1", port: endpointPort, using: ScrcpyVideoSocket.parameters)
            connection.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    print("[ScrcpyControlClient] Control channel failed: \(error)")
                }
            }
            self.connection = connection
            connection.start(queue: self.queue)
            self.drain(connection)
        }
    }

    func disconnect() {
        queue.async {
            self.connection?.cancel()
            self.connection = nil
        }
    }

    func requestKeyframe() {
        send(data: Data([17]))
    }

    private func drain(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] _, _, isComplete, error in
            guard !isComplete, error == nil else { return }
            self?.drain(connection)
        }
    }

    func sendTouchEvent(action: UInt8, x: UInt32, y: UInt32, width: UInt16, height: UInt16) {
        var data = Data()
        data.append(2) // Type 2: Inject touch event
        data.append(action) // 0: down, 1: up, 2: move
        
        // Pointer ID (8 bytes) - typically 0xFFFFFFFFFFFFFFFF for single touch/mouse
        let pointerId: UInt64 = 0xFFFFFFFFFFFFFFFF
        withUnsafeBytes(of: pointerId.bigEndian) { data.append(contentsOf: $0) }
        
        // X, Y (4 bytes each)
        withUnsafeBytes(of: x.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { data.append(contentsOf: $0) }
        
        // Width, Height (2 bytes each)
        withUnsafeBytes(of: width.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: height.bigEndian) { data.append(contentsOf: $0) }
        
        // Pressure (2 bytes) - 0 to 65535
        let pressure: UInt16 = action == 1 ? 0 : 32767
        withUnsafeBytes(of: pressure.bigEndian) { data.append(contentsOf: $0) }
        
        // Action Button (4 bytes)
        let actionButton: UInt32 = 0
        withUnsafeBytes(of: actionButton.bigEndian) { data.append(contentsOf: $0) }
        
        // Buttons (4 bytes)
        let buttons: UInt32 = action == 1 ? 0 : 1 // 1 for primary button
        withUnsafeBytes(of: buttons.bigEndian) { data.append(contentsOf: $0) }
        
        send(data: data)
    }
    
    func sendKeyEvent(action: UInt8, keycode: UInt32, metaState: UInt32 = 0) {
        var data = Data()
        data.append(0) // Type 0: Inject key event
        data.append(action) // 0: down, 1: up
        
        // Keycode (4 bytes)
        withUnsafeBytes(of: keycode.bigEndian) { data.append(contentsOf: $0) }
        
        // Repeat (4 bytes)
        let repeatCount: UInt32 = 0
        withUnsafeBytes(of: repeatCount.bigEndian) { data.append(contentsOf: $0) }
        
        // Meta state (4 bytes)
        withUnsafeBytes(of: metaState.bigEndian) { data.append(contentsOf: $0) }
        
        send(data: data)
    }
    
    func sendScrollEvent(x: Int32, y: Int32, width: UInt16, height: UInt16, scrollX: Float, scrollY: Float) {
        var data = Data()
        data.append(3) // Type 3: Inject scroll event
        
        // Position X, Y (4 bytes each)
        withUnsafeBytes(of: x.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { data.append(contentsOf: $0) }
        
        // Width, Height (2 bytes each)
        withUnsafeBytes(of: width.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: height.bigEndian) { data.append(contentsOf: $0) }
        
        // Convert to 16-bit fixed point with separate sensitivity multipliers (horizontal is inverted)
        let hSensitivity: Float = 0.05
        let vSensitivity: Float = 0.05
        let hscroll = floatToI16fp((-scrollX * hSensitivity) / 16.0)
        let vscroll = floatToI16fp((scrollY * vSensitivity) / 16.0)
        
        withUnsafeBytes(of: hscroll.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: vscroll.bigEndian) { data.append(contentsOf: $0) }
        
        // Buttons (4 bytes)
        let buttons: UInt32 = 0
        withUnsafeBytes(of: buttons.bigEndian) { data.append(contentsOf: $0) }
        
        send(data: data)
    }
    
    private func floatToI16fp(_ f: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, f))
        var i = Int32(clamped * 32768.0)
        if i >= 32767 {
            i = 32767
        } else if i <= -32768 {
            i = -32768
        }
        return Int16(i)
    }
    
    func sendResizeDisplay(width: UInt16, height: UInt16) {
        var data = Data()
        data.append(21) // Type 21: Resize display
        withUnsafeBytes(of: width.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: height.bigEndian) { data.append(contentsOf: $0) }
        send(data: data)
    }
    
    private func send(data: Data) {
        queue.async {
            self.connection?.send(content: data, completion: .contentProcessed({ error in
                if let error = error {
                    print("[ScrcpyControlClient] Send error: \(error)")
                }
            }))
        }
    }
}
