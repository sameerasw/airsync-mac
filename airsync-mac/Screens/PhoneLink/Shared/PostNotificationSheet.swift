import PhoneLinkEngine
import PhoneLinkKit
import SwiftUI

struct PostNotificationSheet: View {
    let help: PostNotificationHelp
    let phoneName: String
    private let code: CGImage
    @Environment(\.dismiss) private var dismiss

    init(help: PostNotificationHelp, phoneName: String) {
        self.help = help
        self.phoneName = phoneName
        code = help.qrCode()
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Allow Notifications on Your Phone")
                .font(.title2.weight(.semibold))
            Text("Scan this code with \(phoneName), or open \(PostNotificationHelp.shortLink) on it, then allow Link to Windows to send notifications.")
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Image(code, scale: 2, label: Text("QR code that opens \(PostNotificationHelp.shortLink)"))
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: 180, height: 180)
            Text(verbatim: PostNotificationHelp.shortLink)
                .font(.headline)
                .textSelection(.enabled)
            Button("Maybe Later") { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(24)
        .frame(width: 380)
    }
}
