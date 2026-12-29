import DiskArbitration
import Foundation
import IOKit
import IOKit.storage

/// A disk or partition known to macOS.
public struct Disk: Sendable, Identifiable, Equatable {
    public var id: String { bsdName }
    /// For example "disk4s1".
    public var bsdName: String
    public var size: Int64
    public var name: String?
    public var filesystem: Filesystem?
    /// Where macOS itself has mounted it.
    public var mountPoint: String?
    public var isInternal: Bool
    public var isWhole: Bool
    public var isWritable: Bool
    /// The partition's type as recorded in the partition table.
    public var partitionType: String?
    public var model: String?

    public var devicePath: String { "/dev/\(bsdName)" }
    /// Unbuffered access: the guest has its own cache, and a second copy of
    /// the data in the Mac's cache could go stale.
    var rawDevicePath: String { "/dev/r\(bsdName)" }
    /// "disk4" for "disk4s1".
    public var wholeDiskName: String {
        guard let end = bsdName.dropFirst(4).firstIndex(of: "s") else { return bsdName }
        return String(bsdName[..<end])
    }

    public var isMountable: Bool {
        guard let filesystem else {
            return partitionType.map { Disk.foreignPartitionTypes.contains($0) } ?? false
        }
        return filesystem.engine != .unsupported && filesystem != .partitionTable
    }

    public var isImage: Bool { model == "Disk Image" }

    /// Images macOS attaches for itself, such as simulator runtimes.
    public var isSystemImage: Bool { mountPoint?.hasPrefix("/Library/Developer/CoreSimulator/") ?? false }

    public var typeDescription: String {
        filesystem?.displayName ?? partitionType.map { Disk.partitionTypeNames[$0] ?? $0 } ?? "Unknown"
    }

    /// Types whose contents are worth a try before anything is known about them.
    static let foreignPartitionTypes: Set<String> = [
        "0FC63DAF-8483-4772-8E79-3D69D8477DE4", "E6D6D379-F507-44C2-A23C-238F2A3DF928",
        "A19D880F-05FC-4D3B-A006-743F0F84911E", "CA7D7CCB-63ED-4C53-861C-1742536059CC",
        "933AC7E1-2EB4-4F13-B844-0E14E2AEF915", "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709",
        "B921B045-1DF0-41C3-AF44-4C6F280D3FAE", "Linux", "Linux_LVM", "Linux_RAID",
        "6A898CC3-1DD2-11B2-99A6-080020736631", "516E7CBA-6ECF-11D6-8FF8-00022D09712B",
        "516E7CB6-6ECF-11D6-8FF8-00022D09712B", "49F48D5A-B10E-11DC-B99B-0019D1879648",
        "824CC7A0-36A8-11E3-890A-952519AD3F61", "42465331-3BA3-10F1-802A-4861696B7521",
        "FreeBSD", "NetBSD", "OpenBSD", "0xEB", "0x81",
        // macOS would have recognised the newer format by itself.
        "Apple_HFS",
    ]

    static let partitionTypeNames: [String: String] = [
        "0FC63DAF-8483-4772-8E79-3D69D8477DE4": "Linux filesystem",
        "933AC7E1-2EB4-4F13-B844-0E14E2AEF915": "Linux home",
        "4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709": "Linux root (x86-64)",
        "B921B045-1DF0-41C3-AF44-4C6F280D3FAE": "Linux root (ARM64)",
        "E6D6D379-F507-44C2-A23C-238F2A3DF928": "Linux LVM",
        "A19D880F-05FC-4D3B-A006-743F0F84911E": "Linux RAID",
        "CA7D7CCB-63ED-4C53-861C-1742536059CC": "LUKS encrypted",
        "6A898CC3-1DD2-11B2-99A6-080020736631": "ZFS",
        "6A945A3B-1DD2-11B2-99A6-080020736631": "ZFS reserved",
        "516E7CBA-6ECF-11D6-8FF8-00022D09712B": "FreeBSD ZFS",
        "516E7CB6-6ECF-11D6-8FF8-00022D09712B": "FreeBSD UFS",
        "49F48D5A-B10E-11DC-B99B-0019D1879648": "NetBSD UFS",
        "824CC7A0-36A8-11E3-890A-952519AD3F61": "OpenBSD data",
        "42465331-3BA3-10F1-802A-4861696B7521": "Haiku BFS",
        "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F": "Linux swap",
        "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7": "Windows data",
        "E3C9E316-0B5C-4DB8-817D-F92DF00215AE": "Windows reserved",
        "DE94BBA4-06D1-4D40-A16A-BFD50179D6AC": "Windows recovery",
        "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": "EFI system",
        "GUID_partition_scheme": "GPT disk",
        "FDisk_partition_scheme": "MBR disk",
        "Linux_LVM": "Linux LVM",
        "Linux_RAID": "Linux RAID",
        "Windows_NTFS": "Windows data",
        "0xEB": "Haiku BFS",
        "0x81": "Minix",
    ]
}

/// Looks up and controls disks through macOS's DiskArbitration service.
public enum DiskCatalog {
    public static func all() throws -> [Disk] {
        let session = try makeSession()
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOMediaClass), &iterator) == KERN_SUCCESS
        else { throw AnyMountError.message("Could not read the list of disks.") }
        defer { IOObjectRelease(iterator) }
        var disks: [Disk] = []
        while case let media = IOIteratorNext(iterator), media != 0 {
            defer { IOObjectRelease(media) }
            if let handle = DADiskCreateFromIOMedia(nil, session, media), let disk = describe(handle) {
                disks.append(disk)
            }
        }
        return disks.sorted { $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending }
    }

    /// Accepts "disk4s1", "/dev/disk4s1" or "/dev/rdisk4s1".
    public static func find(_ identifier: String) throws -> Disk {
        guard let name = bsdName(from: identifier) else {
            throw AnyMountError.message("\(identifier) is not a disk identifier such as disk4s1.")
        }
        let session = try makeSession()
        guard let handle = DADiskCreateFromBSDName(nil, session, name), let disk = describe(handle) else {
            throw AnyMountError.message("There is no disk \(name). Run \"anymount list\" to see what is connected.")
        }
        return disk
    }

    static func bsdName(from identifier: String) -> String? {
        var name = Substring(identifier)
        if name.hasPrefix("/dev/") { name = name.dropFirst(5) }
        if name.hasPrefix("rdisk") { name = name.dropFirst() }
        guard name.wholeMatch(of: #/disk[0-9]+(s[0-9]+)*/#) != nil else { return nil }
        return String(name)
    }

    /// Partitions of a whole disk.
    public static func partitions(of disk: Disk) throws -> [Disk] {
        try all().filter { $0.bsdName != disk.bsdName && $0.wholeDiskName == disk.bsdName }
    }

    static func makeSession() throws -> DASession {
        guard let session = DASessionCreate(nil) else {
            throw AnyMountError.message("Could not reach macOS's disk service.")
        }
        return session
    }

    private static func describe(_ handle: DADisk) -> Disk? {
        guard let info = DADiskCopyDescription(handle) as? [CFString: Any],
            let name = info[kDADiskDescriptionMediaBSDNameKey] as? String
        else { return nil }
        let content = info[kDADiskDescriptionMediaContentKey] as? String
        let whole = info[kDADiskDescriptionMediaWholeKey] as? Bool ?? false
        var filesystem = (info[kDADiskDescriptionVolumeKindKey] as? String).flatMap(Filesystem.init(volumeKind:))
        // Only disks the user already owns, such as attached images, can be
        // read here without asking for a password.
        if filesystem == nil {
            let descriptor = open("/dev/r\(name)", O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                filesystem = Filesystem.detect(fileDescriptor: descriptor)
                close(descriptor)
            }
        }
        return Disk(
            bsdName: name,
            size: (info[kDADiskDescriptionMediaSizeKey] as? NSNumber)?.int64Value ?? 0,
            name: info[kDADiskDescriptionVolumeNameKey] as? String
                ?? (whole ? nil : info[kDADiskDescriptionMediaNameKey] as? String).flatMap { $0.isEmpty ? nil : $0 },
            filesystem: filesystem,
            mountPoint: (info[kDADiskDescriptionVolumePathKey] as? URL)?.path,
            isInternal: info[kDADiskDescriptionDeviceInternalKey] as? Bool ?? false,
            isWhole: whole,
            isWritable: info[kDADiskDescriptionMediaWritableKey] as? Bool ?? false,
            partitionType: content.flatMap { $0.isEmpty ? nil : $0 },
            model: (info[kDADiskDescriptionDeviceModelKey] as? String)?.trimmingCharacters(in: .whitespaces)
        )
    }
}

/// Reserves disks while the guest uses them, so macOS does not mount them
/// underneath it, and reports when one is unplugged.
final class DiskReservation {
    private let session: DASession
    private let queue = DispatchQueue(label: "anymount.disks")
    private var handles: [DADisk] = []
    private let names: Set<String>
    private let onDisappear: () -> Void

    init(bsdNames: [String], onDisappear: @escaping () -> Void) throws {
        self.names = Set(bsdNames)
        self.onDisappear = onDisappear
        session = try DiskCatalog.makeSession()
        DASessionSetDispatchQueue(session, queue)
        handles = bsdNames.compactMap { DADiskCreateFromBSDName(nil, session, $0) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            let reservation = Unmanaged<DiskReservation>.fromOpaque(context!).takeUnretainedValue()
            if let name = DADiskGetBSDName(disk), reservation.names.contains(String(cString: name)) {
                reservation.onDisappear()
            }
        }, context)
        // Refuse mount attempts outright; a claim alone only blocks other claims.
        DARegisterDiskMountApprovalCallback(session, nil, { disk, context in
            let reservation = Unmanaged<DiskReservation>.fromOpaque(context!).takeUnretainedValue()
            guard let name = DADiskGetBSDName(disk), reservation.names.contains(String(cString: name)) else { return nil }
            return DiskReservation.refusal()
        }, context)
        for handle in handles {
            // Attached images are already claimed by macOS's image service. It
            // never answers a request to let go, and until that times out ten
            // seconds later every other disk on the Mac has to wait. Refusing
            // mounts, above, protects those well enough.
            if DADiskIsClaimed(handle) { continue }
            DADiskClaim(
                handle, DADiskClaimOptions(kDADiskClaimOptionDefault), { _, _ in DiskReservation.refusal() }, nil, nil, nil)
        }
    }

    private static func refusal() -> Unmanaged<DADissenter> {
        Unmanaged.passRetained(
            DADissenterCreate(nil, DAReturn(kDAReturnExclusiveAccess), "In use by AnyMount" as CFString))
    }

    func release() {
        for handle in handles { DADiskUnclaim(handle) }
        handles = []
        DASessionSetDispatchQueue(session, nil)
    }
}
