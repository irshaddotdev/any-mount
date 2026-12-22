import AppKit

/// The standard About window, with the terms the app is offered under.
@MainActor enum About {
    static let terms = """
        Free to use, copy, change and share under the MIT License.

        Provided “as is”, without warranty of any kind. You use it at your own risk: the author is not \
        liable for lost data, damaged disks or any other loss. Keep a backup of every disk that matters.
        """

    static func show() {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ]
        let credits = NSMutableAttributedString(string: terms, attributes: attributes)
        if let folder = Bundle.main.url(forResource: "Licenses", withExtension: nil) {
            credits.append(NSAttributedString(string: "\n\n", attributes: attributes))
            credits.append(NSAttributedString(
                string: "Licenses and bundled software", attributes: attributes.merging([.link: folder]) { $1 }))
        }
        // The app has no Dock icon, so it does not come forward by itself.
        NSApplication.shared.activate()
        // An empty build number, which would only repeat the version.
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits, .version: ""])
    }
}
