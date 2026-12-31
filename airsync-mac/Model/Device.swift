//
//  Device.swift
//  airsync-mac
//
//  Created by Sameera Sandakelum on 2025-07-28.
//

import Foundation

struct Device: Codable, Hashable, Identifiable {
    let id = UUID()
    
    var name: String
    let ipAddress: String
    let port: Int
    let version: String
    let adbPorts: [String]
    let deviceId: String
    var manufacturer: String? = nil
    var model: String? = nil

    private enum CodingKeys: String, CodingKey {
        case name, ipAddress, port, version, adbPorts, deviceId, manufacturer, model
    }
}

extension Device {
    var isBLE: Bool {
        return ipAddress == "BLE" || ipAddress == "Bluetooth LE"
    }
    
    var isRegularConnection: Bool {
        return !ipAddress.isEmpty && !isBLE
    }

    var isSamsung: Bool {
        if let manufacturer, manufacturer.localizedCaseInsensitiveContains("samsung") {
            return true
        }
        if let model, Self.matchesSamsungIdentifier(model) {
            return true
        }
        if Self.matchesSamsungIdentifier(name) {
            return true
        }
        if !deviceId.isEmpty, AppState.shared.samsungPhoneLinkDeviceIds.contains(deviceId) {
            return true
        }
        return false
    }

    private static func matchesSamsungIdentifier(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("samsung")
            || lower.contains("galaxy")
            || lower.hasPrefix("sm-")
            || lower.contains(" sm-")
    }
}

struct MockData{
    static let sampleDevice = Device(
        name: "Test Device",
        ipAddress: "192.168.1.100",
        port: 8080,
        version: "2.0.0",
        adbPorts: ["5555"],
        deviceId: "test_device_id"
    )

    static let sampleNotificaiton = Notification(
        title: "Sample title",
        body: "Sample text body",
        app: "AirSync",
        nid: "23987423984789234",
        package: "sameerasw.airsync",
        priority: "",
        actions: []
    )

    static let sampleMusic: DeviceStatus.Music = .init(
        isPlaying: true,
        title: "Sample Music Title",
        artist: "Sample Artist",
        volume: 50,
        isMuted: false,
        albumArt: "",
        likeStatus: "none",
        duration: 214,
        position: 42,
        isBuffering: false
    )

    static let sampleDevices = [
        Device(name: "Test Device 1", ipAddress: "192.168.1.101", port: 8080, version: "2.0.0", adbPorts: ["5555"], deviceId: "device_id_1"),
        Device(name: "Test Device 2", ipAddress: "192.168.1.102", port: 8080, version: "2.0.0", adbPorts: ["5555"], deviceId: "device_id_2"),
        Device(name: "Test Device 3", ipAddress: "192.168.1.103", port: 8080, version: "2.0.0", adbPorts: ["5555"], deviceId: "device_id_3")
    ]
}
