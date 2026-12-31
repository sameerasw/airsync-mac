//
//  StreamLineBuffer.swift
//  airsync-mac
//

import Foundation

nonisolated struct StreamLineBuffer {
    private var pending = Data()

    mutating func append(_ data: Data) -> [Data] {
        pending.append(data)
        var lines: [Data] = []
        while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
            let line = pending[pending.startIndex..<newline]
            pending = Data(pending[pending.index(after: newline)...])
            if !line.isEmpty { lines.append(Data(line)) }
        }
        return lines
    }

    mutating func reset() {
        pending.removeAll()
    }
}
