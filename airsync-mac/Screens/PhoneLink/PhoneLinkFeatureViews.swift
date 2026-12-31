import PhoneLinkEngine
import PhoneLinkKit
import SwiftUI

private extension View {
    func withPhoneLinkEnvironment(_ phoneLink: PhoneLinkManager) -> some View {
        self
            .environment(phoneLink.controller)
            .environment(phoneLink.navigator)
            .environment(phoneLink.calls)
            .environment(phoneLink.callControl)
            .environment(phoneLink.messages)
            .environment(phoneLink.contacts)
            .environment(phoneLink.photos)
            .environment(phoneLink.wallpaper)
            .environment(phoneLink.screenMirroring)
            .environment(phoneLink.pairing)
            .environment(phoneLink.settings)
            .environment(phoneLink.notifications)
            .environment(phoneLink.deviceStatus)
            .environment(phoneLink.mediaControls)
            .environment(phoneLink.phoneApps)
    }
}

struct PhoneLinkMessagesView: View {
    @ObservedObject var phoneLink = PhoneLinkManager.shared

    var body: some View {
        HSplitView {
            ConversationListColumn()
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 380)
            ConversationDetailColumn()
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
        .withPhoneLinkEnvironment(phoneLink)
    }
}

struct PhoneLinkCallsView: View {
    @ObservedObject var phoneLink = PhoneLinkManager.shared

    var body: some View {
        HSplitView {
            CallListColumn()
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 380)
            CallDetailColumn()
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
        .withPhoneLinkEnvironment(phoneLink)
    }
}

struct PhoneLinkContactsView: View {
    @ObservedObject var phoneLink = PhoneLinkManager.shared

    var body: some View {
        HSplitView {
            ContactListColumn()
                .frame(minWidth: 240, idealWidth: 280, maxWidth: 380)
            ContactDetailColumn()
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        }
        .withPhoneLinkEnvironment(phoneLink)
    }
}

struct PhoneLinkPhotosView: View {
    @ObservedObject var phoneLink = PhoneLinkManager.shared

    var body: some View {
        PhotoGridColumn()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .withPhoneLinkEnvironment(phoneLink)
    }
}
