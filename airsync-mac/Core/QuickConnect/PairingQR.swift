//
//  PairingQR.swift
//  airsync-mac
//

import Foundation

nonisolated enum PairingQR {
    enum Format {
        case legacy
        case v2
    }

    // Released Android apps only read the legacy form
    static let current = Format.legacy

    private static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    static func text(format: Format, ip: String, port: UInt16, name: String, isPlus: Bool, key: String) -> String {
        switch format {
        case .legacy:
            return "airsync://\(ip):\(port)?name=\(encode(name))?plus=\(isPlus)?key=\(key)"
        case .v2:
            return "airsync://pair?v=2&ip=\(encode(ip))&port=\(port)&name=\(encode(name))&plus=\(isPlus)&key=\(encode(key))"
        }
    }
}
