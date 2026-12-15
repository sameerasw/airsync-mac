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
    private var onClipboard: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "com.sameerasw.airsync.scrcpy.control", qos: .userInteractive)

    func connect(port: UInt16, onClipboard: @escaping @Sendable (String) -> Void) {
        queue.async {
            self.onClipboard = onClipboard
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
            self.readMessage(connection)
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

    private func read(_ connection: NWConnection, _ count: Int, then handler: @escaping @Sendable (Data) -> Void) {
        guard count > 0 else {
            handler(Data())
            return
        }
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            guard let data, data.count == count, error == nil else { return }
            handler(data)
        }
    }

    private func readMessage(_ connection: NWConnection) {
        read(connection, 1) { [self] type in
            switch type.first {
            case 0:
                read(connection, 4) { [self] length in
                    let size = length.reduce(0) { $0 << 8 | Int($1) }
                    guard size <= Self.maxClipboardSize else { return }
                    read(connection, size) { [self] payload in
                        onClipboard?(String(decoding: payload, as: UTF8.self))
                        readMessage(connection)
                    }
                }
            case 1:
                read(connection, 8) { [self] _ in readMessage(connection) }
            case 2:
                read(connection, 4) { [self] header in
                    let size = header.suffix(2).reduce(0) { $0 << 8 | Int($1) }
                    read(connection, size) { [self] _ in readMessage(connection) }
                }
            default:
                print("[ScrcpyControlClient] Unknown device message")
            }
        }
    }

    private static let maxClipboardSize = 256 * 1024
    private static let keyboardId: UInt16 = 1
    private static let keyboardDescriptor: [UInt8] = [
        0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
        0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
        0x75, 0x08, 0x95, 0x01, 0x81, 0x01,
        0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x75, 0x01, 0x95, 0x05, 0x91, 0x02,
        0x75, 0x03, 0x95, 0x01, 0x91, 0x01,
        0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x15, 0x00, 0x25, 0x65, 0x75, 0x08, 0x95, 0x06, 0x81, 0x00,
        0xC0
    ]

    func createKeyboard() {
        var data = Data([12])
        append(Self.keyboardId, to: &data)
        append(UInt16(0), to: &data)
        append(UInt16(0), to: &data)
        data.append(0)
        append(UInt16(Self.keyboardDescriptor.count), to: &data)
        data.append(contentsOf: Self.keyboardDescriptor)
        send(data: data)
    }

    func sendKeyboardReport(modifiers: UInt8, keys: [UInt8]) {
        var data = Data([13])
        append(Self.keyboardId, to: &data)
        append(UInt16(8), to: &data)
        data.append(contentsOf: [modifiers, 0])
        data.append(contentsOf: (keys + Array(repeating: 0, count: 6)).prefix(6))
        send(data: data)
    }

    func setDisplayPower(on: Bool) {
        send(data: Data([10, on ? 1 : 0]))
    }

    func setClipboard(_ text: String, paste: Bool) {
        var bytes = Array(text.utf8.prefix(Self.maxClipboardSize - 14))
        while !bytes.isEmpty && String(bytes: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        var data = Data([9])
        append(UInt64(0), to: &data)
        data.append(paste ? 1 : 0)
        append(UInt32(bytes.count), to: &data)
        data.append(contentsOf: bytes)
        send(data: data)
    }

    func expandNotifications() { send(data: Data([5])) }

    func collapsePanels() { send(data: Data([7])) }

    func rotateDevice() { send(data: Data([11])) }

    func tapKey(_ keycode: UInt32) {
        sendKeyEvent(action: 0, keycode: keycode)
        sendKeyEvent(action: 1, keycode: keycode)
    }

    private func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    static let mousePointer = UInt64.max
    static let firstFinger = UInt64.max - 1
    static let secondFinger = UInt64.max - 2

    func sendTouchEvent(action: UInt8, x: UInt32, y: UInt32, width: UInt16, height: UInt16, pointerId: UInt64 = mousePointer) {
        var data = Data()
        data.append(2) // Type 2: Inject touch event
        data.append(action) // 0: down, 1: up, 2: move
        
        // Pointer ID (8 bytes)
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
        let buttons: UInt32 = action == 1 || pointerId != Self.mousePointer ? 0 : 1 // 1 for primary button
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
