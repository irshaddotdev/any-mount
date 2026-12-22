import AnyMountKit
import AppKit
import Observation
import UniformTypeIdentifiers

/// State behind the menu bar panel.
@MainActor @Observable
public final class DiskModel {
    public struct PassphraseRequest {
        var volumeID: String
        var isRetry: Bool
        var answer: (String?) -> Void
    }

    /// A disk that turned out to hold several volumes, such as an LVM group.
    struct VolumeChoice {
        var target: String
        var volumeID: String
        var readOnly: Bool
        var volumes: [GuestVolume]
    }

    public struct Notice: Equatable {
        var isError: Bool
        var text: String
    }

    public internal(set) var volumes: [Volume] = []
    /// Volumes being mounted or unmounted, by ID.
    var working: [String: String] = [:]
    var notice: Notice?
    var passphraseRequest: PassphraseRequest?
    var volumeChoice: VolumeChoice?
    @ObservationIgnored private var monitor: DiskMonitor?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    public init() {}

    /// Begins following disks as they come and go.
    public func start() {
        refresh()
        do {
            monitor = try DiskMonitor { [weak self] in Task { @MainActor in self?.refresh() } }
        } catch {
            notice = Notice(isError: true, text: error.localizedDescription)
        }
    }

    /// Reloads the list. One disk sets off a burst of events, so wait them out.
    public func refresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let result = await Task.detached { Result { try MountManager.volumes() } }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let volumes): self.volumes = volumes
            case .failure(let error): notice = Notice(isError: true, text: error.localizedDescription)
            }
        }
    }

    func mount(_ volume: Volume, readOnly: Bool = false) { mount(volume.target, id: volume.id, readOnly: readOnly) }

    func mount(_ inner: GuestVolume, of choice: VolumeChoice) {
        mount(choice.target, id: choice.volumeID, readOnly: choice.readOnly, inner: inner.name)
    }

    private func mount(_ target: String, id: String, readOnly: Bool, inner: String? = nil) {
        perform(id, "Mounting…") { [weak self] in
            var options = MountOptions()
            options.readOnly = readOnly
            options.volume = inner
            do {
                let outcome = try await MountManager.mount([target], options: options) { isRetry in
                    await self?.askForPassphrase(id, isRetry: isRetry)
                }
                await self?.didMount(outcome)
            } catch AnyMountError.chooseVolume(let volumes) {
                await self?.offer(VolumeChoice(target: target, volumeID: id, readOnly: readOnly, volumes: volumes))
            }
        }
    }

    private func offer(_ choice: VolumeChoice) { volumeChoice = choice }

    private func didMount(_ outcome: MountOutcome) {
        NSWorkspace.shared.open(URL(fileURLWithPath: outcome.mountPoint))
        if !outcome.warnings.isEmpty {
            notice = Notice(isError: false, text: outcome.warnings.joined(separator: "\n"))
        }
    }

    func unmount(_ volume: Volume, eject: Bool = false) {
        perform(volume.id, eject ? "Ejecting…" : "Unmounting…") {
            try MountManager.unmount(volume.target, eject: eject)
        }
    }

    func openImage() {
        let panel = NSOpenPanel()
        panel.message = "Choose a raw disk image (.img, .iso, .raw)"
        panel.prompt = "Mount"
        panel.allowedContentTypes = [.data]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        mount(url.path, id: url.path, readOnly: false)
    }

    func reveal(_ volume: Volume) {
        if let mountPoint = volume.mountPoint { NSWorkspace.shared.open(URL(fileURLWithPath: mountPoint)) }
    }

    private func perform(_ id: String, _ label: String, _ work: @escaping @Sendable () async throws -> Void) {
        guard working[id] == nil else { return }
        working[id] = label
        notice = nil
        volumeChoice = nil
        Task {
            // Mounting blocks while it waits, so keep it off the main thread.
            let result = await Task.detached { () -> Result<Void, Error> in
                do { return .success(try await work()) } catch { return .failure(error) }
            }.value
            working[id] = nil
            switch result {
            case .success, .failure(AnyMountError.passphraseRequired): break
            case .failure(let error): notice = Notice(isError: true, text: error.localizedDescription)
            }
            refresh()
        }
    }

    private func askForPassphrase(_ id: String, isRetry: Bool) async -> String? {
        await withCheckedContinuation { continuation in
            // Only one question fits on screen; a second one gives way.
            passphraseRequest?.answer(nil)
            passphraseRequest = PassphraseRequest(volumeID: id, isRetry: isRetry) { [weak self] answer in
                self?.passphraseRequest = nil
                continuation.resume(returning: answer)
            }
        }
    }
}
