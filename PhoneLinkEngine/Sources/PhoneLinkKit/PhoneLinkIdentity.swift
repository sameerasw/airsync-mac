import Foundation

enum PhoneLinkIdentity {
    static let bundleID: String = {
        Bundle.main.bundleIdentifier ?? "com.sameerasw.airsync"
    }()
}
