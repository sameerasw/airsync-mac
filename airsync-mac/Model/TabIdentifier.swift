//
//  TabIdentifier.swift
//  AirSync
//
//  Created by Sameera Sandakelum on 2025-09-20.
//

import SwiftUI

enum TabIdentifier: String, CaseIterable, Identifiable {
    case notifications = "notifications.tab"
    case messages = "messages.tab"
    case calls = "calls.tab"
    case contacts = "contacts.tab"
    case photos = "photos.tab"
    case apps = "apps.tab"
    case settings = "settings.tab"
    case qr = "qr.tab"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .notifications: return "bell.badge"
        case .messages: return "message.fill"
        case .calls: return "phone.fill"
        case .contacts: return "person.crop.circle"
        case .photos: return "photo.on.rectangle"
        case .apps: return "app"
        case .settings: return "gear"
        case .qr: return "qrcode"
        }
    }

    var shortcut: KeyEquivalent {
        switch self {
        case .notifications: return "1"
        case .messages: return "2"
        case .calls: return "3"
        case .contacts: return "4"
        case .photos: return "5"
        case .apps: return "6"
        case .settings: return ","
        case .qr: return "."
        }
    }

    @MainActor
    static var availableTabs: [TabIdentifier] {
        let hasDevice = AppState.shared.device != nil
        let hasPhoneLink = PhoneLinkManager.shared.isRunning
        var tabs: [TabIdentifier] = []
        if hasDevice || hasPhoneLink {
            tabs.append(.notifications)
            if hasPhoneLink {
                tabs.append(contentsOf: [.messages, .calls, .contacts, .photos])
            }
            tabs.append(.apps)
        } else {
            tabs.append(.qr)
        }
        tabs.append(.settings)
        return tabs
    }
}
