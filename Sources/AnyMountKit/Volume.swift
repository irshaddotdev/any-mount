import DiskArbitration
import Foundation

/// One line in a list of disks: a partition, or an image mounted by AnyMount.
public struct Volume: Sendable, Identifiable, Equatable {
    public enum State: Sendable, Equatable {
        case unmounted
        case mounted(at: String, readOnly: Bool)
        /// macOS mounted it with a driver that cannot write; AnyMount can.
        case readOnlyByMac(at: String)
    }

    public var id: String { target }
    /// What to pass to `mount` and `unmount`.
    public var target: String
    /// "disk4s1", or an image's file name.
    public var identifier: String
    public var name: String?
    public var typeDescription: String
    public var size: Int64?
    public var state: State
    /// The physical disk it is on; nil for image files.
    public var wholeDisk: String?

    public init(
        target: String, identifier: String, name: String?, typeDescription: String, size: Int64?, state: State,
        wholeDisk: String?
    ) {
        self.target = target
        self.identifier = identifier
        self.name = name
        self.typeDescription = typeDescription
        self.size = size
        self.state = state
        self.wholeDisk = wholeDisk
    }

    public var mountPoint: String? {
        switch state {
        case .unmounted: nil
        case .mounted(let path, _), .readOnlyByMac(let path): path
        }
    }
}

extension MountManager {
    /// What a user would want to see: external volumes and everything AnyMount
    /// has mounted. `includeAll` adds internal disks and unusable partitions.
    public static func volumes(includeAll: Bool = false) throws -> [Volume] {
        let active = activeMounts()
        let disks = try DiskCatalog.all()
        let partitioned = Set(disks.filter { !$0.isWhole }.map(\.wholeDiskName))
        var volumes: [Volume] = []
        for disk in disks {
            let mount = active.first { $0.sources.contains(disk.bsdName) }
            if !includeAll, mount == nil,
                disk.isInternal || partitioned.contains(disk.bsdName) || !disk.isMountable || disk.isSystemImage
            {
                continue
            }
            let state: Volume.State =
                if let mount {
                    .mounted(at: mount.mountPoint, readOnly: mount.readOnly)
                } else if let mountPoint = disk.mountPoint {
                    disk.filesystem == .ntfs
                        ? .readOnlyByMac(at: mountPoint) : .mounted(at: mountPoint, readOnly: !disk.isWritable)
                } else {
                    .unmounted
                }
            volumes.append(Volume(
                target: disk.bsdName, identifier: disk.bsdName, name: mount?.label ?? disk.name,
                typeDescription: mount?.typeDescription ?? disk.typeDescription, size: disk.size, state: state,
                wholeDisk: disk.wholeDiskName))
        }
        for mount in active {
            for path in mount.sources where path.hasPrefix("/") {
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                volumes.append(Volume(
                    target: path, identifier: URL(fileURLWithPath: path).lastPathComponent, name: mount.label,
                    typeDescription: mount.typeDescription, size: attributes?[.size] as? Int64,
                    state: .mounted(at: mount.mountPoint, readOnly: mount.readOnly), wholeDisk: nil))
            }
        }
        return volumes
    }
}

/// Reports whenever disks come, go, or change.
public final class DiskMonitor: @unchecked Sendable {
    private let session: DASession
    private let queue = DispatchQueue(label: "anymount.monitor")
    private let onChange: @Sendable () -> Void

    public init(onChange: @escaping @Sendable () -> Void) throws {
        self.onChange = onChange
        session = try DiskCatalog.makeSession()
        DASessionSetDispatchQueue(session, queue)
        let context = Unmanaged.passUnretained(self).toOpaque()
        let notify: DADiskAppearedCallback = { _, context in
            Unmanaged<DiskMonitor>.fromOpaque(context!).takeUnretainedValue().onChange()
        }
        DARegisterDiskAppearedCallback(session, nil, notify, context)
        DARegisterDiskDisappearedCallback(session, nil, notify, context)
        DARegisterDiskDescriptionChangedCallback(
            session, nil, nil,
            { _, _, context in Unmanaged<DiskMonitor>.fromOpaque(context!).takeUnretainedValue().onChange() }, context)
    }

    deinit { DASessionSetDispatchQueue(session, nil) }
}
