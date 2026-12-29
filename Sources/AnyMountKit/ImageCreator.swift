import Foundation

/// Creates formatted disk image files. It only ever writes to new files, never
/// to a physical disk.
public enum ImageCreator {
    public static let formats = [
        "ntfs", "ext4", "ext3", "ext2", "btrfs", "xfs", "f2fs", "jfs", "nilfs2", "zfs", "exfat", "fat32",
    ]

    public static func create(
        path: String, size: Int64, format: String, label: String, passphrase: String? = nil
    ) async throws {
        guard formats.contains(format) else {
            throw AnyMountError.message("Unknown format \(format). Choose one of: \(formats.joined(separator: ", ")).")
        }
        _ = try GuestImage.locate()  // fail before creating anything
        let descriptor = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw systemError("Could not create \(path)") }
        // Sparse: it takes up room only as it fills.
        let sized = ftruncate(descriptor, off_t(size & ~4095))
        close(descriptor)
        do {
            guard sized == 0 else { throw systemError("Could not size \(path)") }
            _ = try await GuestTask.run(
                GuestRequest(op: "format", fsType: format, passphrase: passphrase, label: label),
                disks: [.image(URL(fileURLWithPath: path), readOnly: false)],
                memoryMiB: passphrase == nil ? GuestVM.memoryMiB : GuestVM.encryptedMemoryMiB)
        } catch {
            unlink(path)
            throw error
        }
    }
}
