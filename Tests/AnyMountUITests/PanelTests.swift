import AnyMountKit
import AppKit
import SwiftUI
import Testing

@testable import AnyMountUI

/// Renders the panel in its main states. Set ANYMOUNT_SNAPSHOTS to a folder to
/// keep the pictures and look at them.
@MainActor @Suite struct PanelRendering {
    private static let volumes = [
        Volume(target: "disk4s1", identifier: "disk4s1", name: "Windows", typeDescription: "NTFS",
               size: 500_107_862_016, state: .readOnlyByMac(at: "/Volumes/Windows"), wholeDisk: "disk4"),
        Volume(target: "disk5s2", identifier: "disk5s2", name: nil, typeDescription: "ext4",
               size: 128_035_676_160, state: .unmounted, wholeDisk: "disk5"),
        Volume(target: "disk6s1", identifier: "disk6s1", name: "A rather long volume name for one line",
               typeDescription: "Btrfs", size: 2_000_398_934_016,
               state: .mounted(at: "/Users/me/Volumes/Data", readOnly: true), wholeDisk: "disk6"),
    ]

    private func render(_ name: String, dark: Bool = false, _ configure: (DiskModel) -> Void) throws -> NSSize {
        let model = DiskModel()
        configure(model)
        let view = NSHostingView(rootView: PanelView(model: model).background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        view.frame = NSRect(origin: .zero, size: view.fittingSize)
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = view.appearance
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["ANYMOUNT_SNAPSHOTS"] {
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appending(path: "\(name).png"))
        }
        return view.frame.size
    }

    @Test func empty() throws {
        #expect(try render("empty") { _ in }.width == 360)
    }

    @Test func volumes() throws {
        let size = try render("volumes") { $0.volumes = Self.volumes }
        #expect(size.width == 360 && size.height > 150)
        _ = try render("volumes-dark", dark: true) {
            $0.volumes = Self.volumes
            $0.working["disk5s2"] = "Mounting…"
        }
    }

    @Test func about() throws {
        About.show()
        let window = try #require(NSApplication.shared.windows.first { $0.isVisible && $0.className.contains("About") }
            ?? NSApplication.shared.windows.last { $0.isVisible })
        defer { window.close() }
        let view = try #require(window.contentView)
        func texts(_ view: NSView) -> [String] {
            [(view as? NSTextView)?.string].compactMap { $0 } + view.subviews.flatMap(texts)
        }
        #expect(texts(view).contains { $0.contains("without warranty of any kind") })
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        if let folder = ProcessInfo.processInfo.environment["ANYMOUNT_SNAPSHOTS"] {
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appending(path: "about.png"))
        }
    }

    @Test func passphraseAndError() throws {
        _ = try render("passphrase") {
            $0.volumes = Self.volumes
            $0.passphraseRequest = .init(volumeID: "disk5s2", isRetry: true) { _ in }
        }
        _ = try render("choice") {
            $0.volumes = Self.volumes
            let json = #"[{"name":"ubuntu/root","fsType":"ext4","label":"Root"},{"name":"ubuntu/home","fsType":"btrfs"}]"#
            let inner = try! JSONDecoder().decode([GuestVolume].self, from: Data(json.utf8))
            $0.volumeChoice = .init(target: "disk5s2", volumeID: "disk5s2", readOnly: false, volumes: inner)
        }
        _ = try render("error") {
            $0.volumes = Self.volumes
            $0.notice = .init(isError: true, text: "/Users/me/Volumes/Data is in use. Close anything open on it and try again.")
        }
    }
}
