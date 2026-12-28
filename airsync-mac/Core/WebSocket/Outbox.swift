//
//  Outbox.swift
//  airsync-mac
//

import Foundation

nonisolated struct Outbox {
    enum Kind {
        case notification
        case dismissal
        case clipboard
        case action
    }

    struct Item: Equatable {
        let id: String
        let kind: Kind
        let payload: Data
        let createdAt: Date
        var key: String? = nil
        var transient = false
        var sensitive = false
        var written = false

        var ttl: TimeInterval { kind == .clipboard || kind == .action ? Outbox.shortTTL : Outbox.ttl }
    }

    static let ttl: TimeInterval = 10 * 60
    static let shortTTL: TimeInterval = 2 * 60

    private let maxItems: Int
    private let maxBytes: Int
    private var items: [Item] = []
    private var lastIncomingClipboardAt = Date.distantPast
    private(set) var owner: String?

    init(maxItems: Int = 100, maxBytes: Int = 2 * 1024 * 1024) {
        self.maxItems = maxItems
        self.maxBytes = maxBytes
    }

    mutating func bind(_ owner: String) {
        if self.owner != owner {
            items.removeAll()
            lastIncomingClipboardAt = .distantPast
        }
        self.owner = owner
    }

    mutating func clear() {
        items.removeAll()
        owner = nil
    }

    @discardableResult
    mutating func add(_ item: Item, now: Date = Date()) -> Bool {
        guard owner != nil else { return false }
        expire(now)
        switch item.kind {
        case .notification:
            if item.transient { return false }
            items.removeAll { $0.kind == .notification && $0.key == item.key }
        case .dismissal:
            let queued = items.filter { $0.kind == .notification && $0.key == item.key }
            items.removeAll { $0.kind == .notification && $0.key == item.key }
            if !item.written && !queued.isEmpty && !queued.contains(where: { $0.written }) { return false }
        case .clipboard:
            if item.sensitive || item.createdAt <= lastIncomingClipboardAt { return false }
            items.removeAll { $0.kind == .clipboard }
        case .action:
            if !item.written { return false }
        }
        items.append(item)
        trim()
        return true
    }

    @discardableResult
    mutating func ack(_ id: String) -> Bool {
        let count = items.count
        items.removeAll { $0.id == id }
        return items.count != count
    }

    mutating func remove(_ id: String) {
        items.removeAll { $0.id == id }
    }

    mutating func markWritten(_ id: String) {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].written = true }
    }

    mutating func noteIncomingClipboard(now: Date = Date()) {
        lastIncomingClipboardAt = now
        items.removeAll { $0.kind == .clipboard && $0.createdAt <= now }
    }

    mutating func pending(now: Date = Date()) -> [Item] {
        expire(now)
        return items
    }

    private mutating func expire(_ now: Date) {
        items.removeAll { now.timeIntervalSince($0.createdAt) >= $0.ttl }
    }

    private mutating func trim() {
        var bytes = items.reduce(0) { $0 + $1.payload.count }
        while !items.isEmpty && (items.count > maxItems || bytes > maxBytes) {
            bytes -= items.removeFirst().payload.count
        }
    }

    static func isValidId(_ id: String?) -> Bool {
        guard let id, (1...64).contains(id.count) else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    static func ackJSON(_ id: String) -> Data {
        Data(#"{"type":"ack","data":{"id":"\#(id)"}}"#.utf8)
    }
}

nonisolated struct RecentIds {
    private let capacity: Int
    private var seen = Set<String>()
    private var order: [String] = []

    init(capacity: Int = 1024) {
        self.capacity = capacity
    }

    mutating func firstSighting(_ id: String) -> Bool {
        guard seen.insert(id).inserted else { return false }
        order.append(id)
        if order.count > capacity { seen.remove(order.removeFirst()) }
        return true
    }
}
