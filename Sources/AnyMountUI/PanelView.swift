import AnyMountKit
import SwiftUI

/// The window under the menu bar icon.
public struct PanelView: View {
    @Bindable var model: DiskModel

    public init(model: DiskModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = model.notice {
                NoticeView(notice: notice) { model.notice = nil }
                Divider()
            }
            if let request = model.passphraseRequest {
                PassphraseView(request: request, name: name(of: request.volumeID))
                    .id(request.volumeID + (request.isRetry ? "2" : "1"))
                Divider()
            }
            if let choice = model.volumeChoice {
                ChoiceView(choice: choice, name: name(of: choice.volumeID), model: model)
                Divider()
            }
            if model.volumes.isEmpty {
                ContentUnavailableView(
                    "No external disks", systemImage: "externaldrive",
                    description: Text("Connect a Windows or Linux disk, or open a disk image."))
                    .frame(height: 170)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.volumes) { VolumeRow(volume: $0, model: model) }
                }
                .padding(6)
            }
            Divider()
            HStack {
                Button("Open Disk Image…") { model.openImage() }
                Spacer()
                Button("About") { About.show() }
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .help("Mounted volumes stay mounted.")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 360)
        .onAppear { model.refresh() }
    }

    private func name(of id: String) -> String {
        let volume = model.volumes.first { $0.id == id }
        return volume?.name ?? volume?.identifier ?? URL(fileURLWithPath: id).lastPathComponent
    }
}

private struct VolumeRow: View {
    let volume: Volume
    let model: DiskModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: volume.wholeDisk == nil ? "opticaldisc" : "externaldrive")
                .font(.title2)
                .foregroundStyle(volume.mountPoint == nil ? .secondary : .primary)
                .frame(width: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(volume.name ?? volume.identifier).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let activity = model.working[volume.id] {
                Text(activity).font(.caption).foregroundStyle(.secondary)
                ProgressView().controlSize(.small)
            } else {
                actions
            }
        }
        .padding(8)
        .contentShape(.rect)
        .contextMenu { menu }
    }

    private var detail: String {
        var parts = [volume.typeDescription]
        if let size = volume.size { parts.append(size.formatted(.byteCount(style: .file))) }
        switch volume.state {
        case .mounted(_, readOnly: true), .readOnlyByMac: parts.append("read-only")
        case .mounted, .unmounted: break
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var actions: some View {
        switch volume.state {
        case .unmounted:
            Button("Mount") { model.mount(volume) }
        case .readOnlyByMac:
            Button("Make Writable") { model.mount(volume) }
        case .mounted:
            Button { model.reveal(volume) } label: { Image(systemName: "folder") }
                .help("Show in Finder").accessibilityLabel("Show in Finder")
            Button { model.unmount(volume, eject: volume.wholeDisk != nil) } label: { Image(systemName: "eject") }
                .help("Eject").accessibilityLabel("Eject")
        }
    }

    @ViewBuilder private var menu: some View {
        if volume.mountPoint == nil {
            Button("Mount") { model.mount(volume) }
            Button("Mount Read-Only") { model.mount(volume, readOnly: true) }
        } else {
            Button("Show in Finder") { model.reveal(volume) }
            Button("Unmount") { model.unmount(volume) }
        }
    }
}

private struct PassphraseView: View {
    let request: DiskModel.PassphraseRequest
    let name: String
    @State private var passphrase = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("“\(name)” is encrypted").font(.headline)
            if request.isRetry {
                Text("That passphrase is not correct. Try again.").font(.caption).foregroundStyle(.red)
            }
            SecureField("Passphrase", text: $passphrase)
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(unlock)
            HStack {
                Spacer()
                Button("Cancel") { request.answer(nil) }.keyboardShortcut(.cancelAction)
                Button("Unlock", action: unlock).keyboardShortcut(.defaultAction).disabled(passphrase.isEmpty)
            }
        }
        .padding(14)
        .onAppear { isFocused = true }
    }

    private func unlock() {
        guard !passphrase.isEmpty else { return }
        request.answer(passphrase)
    }
}

private struct ChoiceView: View {
    let choice: DiskModel.VolumeChoice
    let name: String
    let model: DiskModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("“\(name)” holds several volumes").font(.headline)
            // A ZFS pool can have dozens.
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(choice.volumes, id: \.name) { volume in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(volume.name).lineLimit(1).truncationMode(.middle)
                                Text(volume.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Button("Mount") { model.mount(volume, of: choice) }
                        }
                    }
                }
            }
            .frame(maxHeight: 320)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.volumeChoice = nil }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
    }
}

private struct NoticeView: View {
    let notice: DiskModel.Notice
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundStyle(notice.isError ? .orange : .blue)
                .accessibilityLabel(notice.isError ? "Error" : "Note")
            Text(notice.text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            Button(action: dismiss) { Image(systemName: "xmark") }
                .buttonStyle(.borderless).accessibilityLabel("Dismiss")
        }
        .padding(14)
    }
}
