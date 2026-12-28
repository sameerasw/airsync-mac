//
//  MessageEnvelope.swift
//  airsync-mac
//

import Foundation

nonisolated enum MessageEnvelope {
    static let version = 2

    static func stamp(_ json: Data, id: UUID = UUID(), ts: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        guard let start = json.firstIndex(where: { !isSpace($0) }),
              let end = json.lastIndex(where: { !isSpace($0) }),
              json[start] == UInt8(ascii: "{"), json[end] == UInt8(ascii: "}") else { return json }

        let body = json[json.index(after: start)...end].firstIndex(where: { !isSpace($0) })
        if let body, json[body...].starts(with: Data("\"v\"".utf8)) { return json }
        var out = Data("{\"v\":\(version),\"id\":\"\(id.uuidString.lowercased())\",\"ts\":\(ts)".utf8)
        out.reserveCapacity(json.count + out.count + 1)
        if body != end { out.append(UInt8(ascii: ",")) }
        out.append(json[json.index(after: start)...])
        return out
    }

    static func sequence(_ json: Data, sid: String, seq: Int64) -> Data {
        let isSpace: (UInt8) -> Bool = { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }
        guard let start = json.firstIndex(where: { !isSpace($0) }),
              let end = json.lastIndex(where: { !isSpace($0) }),
              json[start] == UInt8(ascii: "{"), json[end] == UInt8(ascii: "}") else { return json }

        let body = json[json.index(after: start)...end].firstIndex(where: { !isSpace($0) })
        var out = Data("{\"sid\":\"\(sid)\",\"seq\":\(seq)".utf8)
        out.reserveCapacity(json.count + out.count + 1)
        if body != end { out.append(UInt8(ascii: ",")) }
        out.append(json[json.index(after: start)...])
        return out
    }
}
