import Foundation

/// A filesystem or container format AnyMount can recognise.
public enum Filesystem: String, Codable, Sendable, CaseIterable {
    // Read and written by macOS itself.
    case fat, exfat, hfsplus, apfs, udf, iso9660
    // Mounted through the Linux guest.
    case ntfs, ext2, ext3, ext4, btrfs, xfs, f2fs, jfs, nilfs2, squashfs, erofs
    // Containers the guest opens first.
    case luks, bitlocker, lvm, raid
    // A disk with partitions rather than a filesystem.
    case partitionTable
    // Recognised so the error can be specific, but not mountable.
    case swap, zfs, refs, bcachefs

    public enum Engine: Sendable { case native, linux, unsupported }

    public var engine: Engine {
        switch self {
        case .fat, .exfat, .hfsplus, .apfs, .udf, .iso9660: .native
        case .swap, .zfs, .refs, .bcachefs: .unsupported
        default: .linux
        }
    }

    /// Whether Linux may try, read-only, when macOS fails. Installer images that
    /// double as partitioned disks can confuse macOS.
    var hasLinuxFallback: Bool { self == .udf || self == .iso9660 }

    public var isEncrypted: Bool { self == .luks || self == .bitlocker }

    public var displayName: String {
        switch self {
        case .fat: "FAT"
        case .exfat: "exFAT"
        case .hfsplus: "Mac OS Extended"
        case .apfs: "APFS"
        case .ntfs: "NTFS"
        case .btrfs: "Btrfs"
        case .xfs: "XFS"
        case .f2fs: "F2FS"
        case .jfs: "JFS"
        case .nilfs2: "NILFS2"
        case .squashfs: "SquashFS"
        case .erofs: "EROFS"
        case .iso9660: "ISO 9660"
        case .udf: "UDF"
        case .luks: "LUKS encrypted"
        case .bitlocker: "BitLocker"
        case .lvm: "LVM"
        case .raid: "Linux RAID"
        case .partitionTable: "Partitioned disk"
        case .swap: "Linux swap"
        case .zfs: "ZFS"
        case .refs: "ReFS"
        case .bcachefs: "bcachefs"
        case .ext2, .ext3, .ext4: rawValue
        }
    }

    /// The name shown for a type string reported by the guest.
    public static func displayName(guestType: String) -> String {
        guestType == "vfat" ? "FAT" : Filesystem(rawValue: guestType)?.displayName ?? guestType
    }
}

extension Filesystem {
    /// How much of a device `detect` needs to see.
    static let probeLength = 128 * 1024

    /// Identifies a filesystem from the first bytes of a device.
    static func detect(in header: Data) -> Filesystem? {
        let bytes = [UInt8](header)
        func has(_ magic: [UInt8], at offset: Int) -> Bool {
            offset + magic.count <= bytes.count && Array(bytes[offset..<offset + magic.count]) == magic
        }
        func has(_ magic: String, at offset: Int) -> Bool { has(Array(magic.utf8), at: offset) }
        func le32(_ offset: Int) -> UInt32 {
            guard offset + 4 <= bytes.count else { return 0 }
            return (0..<4).reduce(0) { $0 | UInt32(bytes[offset + $1]) << (8 * $1) }
        }

        // Containers come first: some leave old signatures further in.
        if has([0x4C, 0x55, 0x4B, 0x53, 0xBA, 0xBE], at: 0) { return .luks }
        if has("-FVE-FS-", at: 3) { return .bitlocker }
        // BitLocker To Go poses as FAT and keeps its identifier further in.
        let bitlockerToGo: [UInt8] = [
            0x3B, 0xD6, 0x67, 0x49, 0x29, 0x2E, 0xD8, 0x4A, 0x83, 0x99, 0xF6, 0xA3, 0x39, 0xE3, 0xD0, 0x01,
        ]
        if has("MSWIN4.1", at: 3), has(bitlockerToGo, at: 424) { return .bitlocker }
        if (0..<4).contains(where: { has("LABELONE", at: $0 * 512) && has("LVM2 001", at: $0 * 512 + 24) }) {
            return .lvm
        }
        if has([0xFC, 0x4E, 0x2B, 0xA9], at: 0) || has([0xFC, 0x4E, 0x2B, 0xA9], at: 4096) { return .raid }

        if has("NTFS    ", at: 3) { return .ntfs }
        if has("EXFAT   ", at: 3) { return .exfat }
        if has("ReFS", at: 3) { return .refs }
        if has("XFSB", at: 0) { return .xfs }
        if has("hsqs", at: 0) { return .squashfs }
        if has("NXSB", at: 32) { return .apfs }
        if has("_BHRfS_M", at: 0x10040) { return .btrfs }
        if has("JFS1", at: 0x8000) { return .jfs }
        if le32(1024) == 0xF2F5_2010 { return .f2fs }
        if le32(1024) == 0xE0F5_E1E2 { return .erofs }
        if has([0x34, 0x34], at: 1024 + 6) { return .nilfs2 }
        if has("H+", at: 1024) || has("HX", at: 1024) { return .hfsplus }
        if has([0x53, 0xEF], at: 1024 + 56) {
            // Extents and 64-bit features mean ext4; a journal alone means ext3.
            let compatible = le32(1024 + 92), incompatible = le32(1024 + 96)
            if incompatible & 0x2C0 != 0 { return .ext4 }
            return compatible & 0x4 != 0 ? .ext3 : .ext2
        }
        let bcachefsMagics: [[UInt8]] = [
            [0xC6, 0x85, 0x73, 0xF6, 0x4E, 0x1A, 0x45, 0xCA, 0x82, 0x65, 0xF5, 0x7F, 0x48, 0xBA, 0x6D, 0x81],
            [0xC6, 0x85, 0x73, 0xF6, 0x66, 0xCE, 0x90, 0xA9, 0xD9, 0x6A, 0x60, 0xCF, 0x80, 0x3D, 0xF7, 0xEF],
        ]
        if bcachefsMagics.contains(where: { has($0, at: 4096 + 24) }) { return .bcachefs }
        if has("SWAPSPACE2", at: 4086) { return .swap }
        // A ZFS label stores its pool settings as text keys from 16 KiB on.
        if header.count > 0x4000, header.dropFirst(0x4000).range(of: Data("pool_guid".utf8)) != nil { return .zfs }
        // UDF discs often carry an ISO 9660 descriptor too.
        for sector in 16..<32 where has("NSR0", at: sector * 2048 + 1) { return .udf }
        if has("CD001", at: 0x8001) { return .iso9660 }

        if has("EFI PART", at: 512) || has("EFI PART", at: 4096) { return .partitionTable }
        guard has([0x55, 0xAA], at: 510) else { return nil }
        if has("FAT32   ", at: 82) || has("FAT12   ", at: 54) || has("FAT16   ", at: 54) || has("FAT     ", at: 54) {
            return .fat
        }
        let entries = (0..<4).map { 446 + $0 * 16 }
        let plausible = entries.allSatisfy { bytes[$0] == 0 || bytes[$0] == 0x80 }
        return plausible && entries.contains(where: { bytes[$0 + 4] != 0 }) ? .partitionTable : nil
    }

    /// Reads and identifies an open device or image. Reads are block aligned,
    /// as raw devices require.
    static func detect(fileDescriptor: Int32) -> Filesystem? {
        var buffer = [UInt8](repeating: 0, count: probeLength)
        var filled = 0
        while filled < buffer.count {
            let count = buffer.withUnsafeMutableBytes {
                pread(fileDescriptor, $0.baseAddress! + filled, $0.count - filled, off_t(filled))
            }
            if count <= 0 { break }
            filled += count
        }
        return detect(in: Data(buffer.prefix(filled)))
    }

    /// Maps what macOS reports for a volume it understands.
    init?(volumeKind: String) {
        switch volumeKind {
        case "msdos": self = .fat
        case "exfat": self = .exfat
        case "hfs": self = .hfsplus
        case "apfs": self = .apfs
        case "ntfs": self = .ntfs
        case "cd9660": self = .iso9660
        case "udf": self = .udf
        default: return nil
        }
    }
}
