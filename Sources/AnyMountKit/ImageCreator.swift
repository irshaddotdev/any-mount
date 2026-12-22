import Foundation

/// Creates formatted disk image files. It only ever writes to new files, never
/// to a physical disk.
public enum ImageCreator {
    public static let formats = [
        "ntfs", "ext4", "ext3", "ext2", "btrfs", "xfs", "f2fs", "jfs", "nilfs2", "exfat", "fat32",
    ]

    public static func create(
        path: String, size: Int64, format: String, label: String, passphrase: String? = nil
    ) async throws {
        guard formats.contains(format) else {
            throw AnyMountError.message("Unknown format \(format). Choose one of: \(formats.joined(separator: ", ")).")
        }
        let guest = try GuestImage.locate()
        let descriptor = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw systemError("Could not create \(path)") }
        // Sparse: it takes up room only as it fills.
        let sized = ftruncate(descriptor, off_t(size & ~4095))
        close(descriptor)
        do {
            guard sized == 0 else { throw systemError("Could not size \(path)") }
            try await run(guest, path: path, request: GuestRequest(
                op: "format", fsType: format, passphrase: passphrase, label: label))
        } catch {
            unlink(path)
            throw error
        }
    }

    private static func run(_ guest: GuestImage, path: String, request: GuestRequest) async throws {
        let console = FileHandle(forWritingAtPath: "/dev/null")!
        let vm = try GuestVM(
            image: guest, disks: [.image(URL(fileURLWithPath: path), readOnly: false)],
            memoryMiB: request.passphrase == nil ? 1024 : 3072, console: console)
        let stopped = AsyncStream<Void> { continuation in vm.onStop = { _ in continuation.finish() } }
        try await vm.start()
        do {
            let client = try await GuestClient.connect(to: vm)
            try client.send(request)
            try client.send(GuestRequest(op: "poweroff"))
        } catch {
            await vm.stop()
            throw error
        }
        for await _ in stopped {}
    }
}
