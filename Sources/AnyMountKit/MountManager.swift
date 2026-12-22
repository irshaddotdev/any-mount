import Foundation

public struct MountOptions: Sendable {
    public var readOnly = false
    public var mountPoint: String?
    /// Which volume to use when the disk holds several.
    public var volume: String?
    /// Unix user and group that act on, and own new files on, Linux filesystems.
    public var owner: (uid: UInt32, gid: UInt32) = (0, 0)
    /// Whether Finder shows the volume.
    public var browse = true
    /// Use the Linux driver even for a filesystem macOS can mount.
    public var forceLinux = false

    public init() {}
}

/// Where a volume ended up and how.
public struct MountOutcome: Sendable {
    public var mountPoint: String
    public var typeDescription: String
    public var readOnly: Bool
    public var warnings: [String]
}

/// Mounts and unmounts volumes, choosing between macOS's drivers and the guest.
public enum MountManager {
    private enum Target {
        case disk(Disk)
        case image(String)

        var description: String {
            switch self {
            case .disk(let disk): disk.bsdName
            case .image(let path): URL(fileURLWithPath: path).lastPathComponent
            }
        }

        /// How a mount records it.
        var source: String {
            switch self {
            case .disk(let disk): disk.bsdName
            case .image(let path): path
            }
        }
    }

    /// Targets ready to hand to a guest.
    private struct OpenedTargets {
        var sources: [ServerConfiguration.DiskSource] = []
        /// One per source; -1 for images, which the guest process opens by path.
        var descriptors: [Int32] = []
        var readOnly: Bool
        var filesystem: Filesystem?

        func close() { for descriptor in descriptors where descriptor >= 0 { Darwin.close(descriptor) } }
    }

    public static func activeMounts() -> [ActiveMount] { Session.live().map(\.mount) }

    /// Mounts a disk identifier or image file. Extra targets are further members
    /// of the same RAID array, LVM group or Btrfs filesystem.
    ///
    /// `passphrase` is called when the volume is encrypted, again after a wrong
    /// answer, and may return nil to give up.
    public static func mount(
        _ identifiers: [String], options: MountOptions = MountOptions(),
        passphrase: (_ isRetry: Bool) async throws -> String?
    ) async throws -> MountOutcome {
        var targets = try identifiers.map(resolve)
        guard let first = targets.first else { throw AnyMountError.message("Name a disk or image to mount.") }
        if targets.count == 1, case .disk(let disk) = first, disk.isWhole {
            targets = [.disk(try onlyVolume(on: disk))]
        }

        // Open devices up front: it may ask for an administrator, and it is the
        // only way to see what an unrecognised partition holds.
        if targets.count == 1, !options.forceLinux, let outcome = try mountNatively(targets[0], options) {
            return outcome
        }
        for case .disk(let disk) in targets {
            if let type = disk.partitionType, type.hasPrefix("Apple_") {
                throw AnyMountError.message("\(disk.bsdName) belongs to macOS (\(type)).")
            }
            if disk.mountPoint != nil {
                // macOS mounts NTFS read-only by itself; take it over.
                let result = try runCommand("/usr/sbin/diskutil", ["unmount", disk.bsdName])
                guard result.status == 0 else { throw AnyMountError.busy(disk.mountPoint!) }
            }
        }

        let opened = try open(targets, readOnly: options.readOnly)
        defer { opened.close() }
        let detected = opened.filesystem
        if let detected, detected.engine == .unsupported {
            throw AnyMountError.message("\(targets[0].description) is \(detected.displayName), which AnyMount cannot mount.")
        }
        // The disk may only now have proved to be something macOS handles.
        if let detected, detected.engine == .native, !options.forceLinux, case .disk(var disk) = targets[0] {
            disk.filesystem = detected
            if let outcome = try mountNatively(.disk(disk), options) { return outcome }
        }

        let id =
            switch targets[0] {
            case .disk(let disk): disk.bsdName
            case .image(let path): Session.identifier(forImage: path)
            }
        if let existing = activeMounts().first(where: { mount in
            targets.contains { mount.sources.contains($0.source) }
        }) {
            throw AnyMountError.message("\(targets[0].description) is already mounted at \(existing.mountPoint).")
        }
        var configuration = ServerConfiguration(
            id: id, disks: opened.sources, guest: try GuestImage.locate(),
            memoryMiB: detected?.isEncrypted == true ? GuestVM.encryptedMemoryMiB : GuestVM.memoryMiB,
            readOnly: opened.readOnly, browse: options.browse,
            mountPoint: options.mountPoint, volume: options.volume,
            uid: realUser.uid, gid: realUser.gid, ownerUID: options.owner.uid, ownerGID: options.owner.gid)

        var isRetry = false
        if detected?.isEncrypted == true {
            guard let answer = try await passphrase(false), !answer.isEmpty else { throw AnyMountError.passphraseRequired }
            configuration.passphrase = answer
        }
        while true {
            do {
                let mount = try await ServerProcess.start(configuration, descriptors: opened.descriptors)
                return MountOutcome(
                    mountPoint: mount.mountPoint, typeDescription: mount.typeDescription,
                    readOnly: mount.readOnly, warnings: mount.warnings)
            } catch AnyMountError.passphraseRequired where configuration.passphrase == nil {
                configuration.memoryMiB = GuestVM.encryptedMemoryMiB
            } catch AnyMountError.passphraseWrong {
                isRetry = true
            }
            guard let answer = try await passphrase(isRetry), !answer.isEmpty else {
                throw isRetry ? AnyMountError.passphraseWrong : AnyMountError.passphraseRequired
            }
            configuration.passphrase = answer
        }
    }

    /// Runs a filesystem's own checker without changing anything.
    public static func check(
        _ identifiers: [String], volume: String? = nil, passphrase: () async throws -> String?
    ) async throws -> CheckResult {
        let targets = try identifiers.map(resolve)
        guard let first = targets.first else { throw AnyMountError.message("Name a disk or image to check.") }
        for target in targets {
            if let mount = activeMounts().first(where: { $0.sources.contains(target.source) }) {
                throw AnyMountError.message("\(target.description) is mounted at \(mount.mountPoint). Unmount it first.")
            }
            // macOS only ever reads NTFS, so its own mount does not get in the way.
            if case .disk(let disk) = target, let mountPoint = disk.mountPoint, disk.filesystem != .ntfs {
                throw AnyMountError.message("\(disk.bsdName) is mounted at \(mountPoint). Unmount it first.")
            }
        }
        let opened = try open(targets, readOnly: true)
        defer { opened.close() }
        if let kind = opened.filesystem, kind == .apfs || kind == .hfsplus || kind.engine == .unsupported {
            throw AnyMountError.message("\(first.description) is \(kind.displayName), which AnyMount cannot check.")
        }
        var request = GuestRequest(op: "check", volume: volume, readOnly: true)
        let encrypted = opened.filesystem?.isEncrypted == true
        if encrypted { request.passphrase = try await passphrase() }
        let disks: [GuestDisk] = zip(opened.sources, opened.sources.indices).map { source, index in
            switch source {
            case .device:
                .device(FileHandle(fileDescriptor: opened.descriptors[index], closeOnDealloc: false), readOnly: true)
            case .image(let path): .image(URL(fileURLWithPath: path), readOnly: true)
            }
        }
        let response = try await GuestTask.run(
            request, disks: disks, memoryMiB: encrypted ? GuestVM.encryptedMemoryMiB : GuestVM.memoryMiB)
        guard let result = response.check else { throw AnyMountError.message("The guest returned no result.") }
        return result
    }

    /// Unmounts by disk identifier, image path, mount point or volume name.
    public static func unmount(_ identifier: String, force: Bool = false, eject: Bool = false) throws {
        let path = URL(fileURLWithPath: identifier).standardizedFileURL.resolvingSymlinksInPath().path
        let bsdName = DiskCatalog.bsdName(from: identifier)
        let live = Session.live()
        let matches = live.filter { _, mount in
            mount.mountPoint == path || mount.sources.contains(path)
                || bsdName.map { name in mount.sources.contains { $0 == name || $0.hasPrefix(name + "s") } } ?? false
        }
        let selected = matches.isEmpty ? live.filter { $0.mount.name == identifier } : matches

        var disks: Set<String> = []
        if selected.isEmpty {
            let all = try DiskCatalog.all()
            let native = all.filter { disk in
                guard let mountPoint = disk.mountPoint, mountPoint != "/" else { return false }
                return disk.bsdName == bsdName || disk.wholeDiskName == bsdName || mountPoint == path
                    || disk.name == identifier
            }
            guard !native.isEmpty else { throw AnyMountError.message("\(identifier) is not mounted.") }
            for disk in native {
                let result = try runCommand(
                    "/usr/sbin/diskutil", ["unmount"] + (force ? ["force"] : []) + [disk.bsdName])
                guard result.status == 0 else { throw AnyMountError.message(result.explanation) }
                disks.insert(disk.wholeDiskName)
                if disk.model == "Disk Image" { try detachImage(disk.wholeDiskName) }
            }
            disks = disks.filter { name in !all.contains { $0.bsdName == name && $0.model == "Disk Image" } }
        }
        for (session, mount) in selected {
            try stop(session, mount, force: force)
            for source in mount.sources {
                if let name = DiskCatalog.bsdName(from: source), let disk = try? DiskCatalog.find(name) {
                    disks.insert(disk.wholeDiskName)
                }
            }
        }
        if eject {
            for disk in disks.sorted() {
                let result = try runCommand("/usr/sbin/diskutil", ["eject", disk])
                guard result.status == 0 else { throw AnyMountError.message(result.explanation) }
            }
        }
    }

    // MARK: Helpers

    private static func open(_ targets: [Target], readOnly: Bool) throws -> OpenedTargets {
        var opened = OpenedTargets(readOnly: readOnly)
        do {
            for (index, target) in targets.enumerated() {
                switch target {
                case .disk(let disk):
                    if !disk.isWritable { opened.readOnly = true }
                    let descriptor = try DeviceAccess.open(disk.rawDevicePath, readOnly: opened.readOnly)
                    opened.descriptors.append(descriptor)
                    opened.sources.append(.device(
                        bsdName: disk.bsdName, descriptor: ServerProcess.firstDescriptor + Int32(index)))
                    opened.filesystem = opened.filesystem ?? Filesystem.detect(fileDescriptor: descriptor)
                case .image(let path):
                    if access(path, W_OK) != 0 { opened.readOnly = true }
                    opened.descriptors.append(-1)
                    opened.sources.append(.image(path: path))
                    opened.filesystem = opened.filesystem ?? Filesystem.detect(path: path)
                }
            }
        } catch {
            opened.close()
            throw error
        }
        return opened
    }

    /// The person at the keyboard, also under sudo.
    private static var realUser: (uid: UInt32, gid: UInt32) {
        let environment = ProcessInfo.processInfo.environment
        if geteuid() == 0, let uid = environment["SUDO_UID"].flatMap(UInt32.init),
            let gid = environment["SUDO_GID"].flatMap(UInt32.init)
        {
            return (uid, gid)
        }
        return (getuid(), getgid())
    }

    private static func resolve(_ identifier: String) throws -> Target {
        if DiskCatalog.bsdName(from: identifier) != nil, !FileManager.default.fileExists(atPath: identifier)
            || identifier.hasPrefix("/dev/")
        {
            return .disk(try DiskCatalog.find(identifier))
        }
        let url = URL(fileURLWithPath: identifier).standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            throw AnyMountError.message("There is no disk or image called \(identifier).")
        }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw AnyMountError.message("\(identifier) is not a disk image file.")
        }
        guard info.st_size > 0, info.st_size % 512 == 0 else {
            throw AnyMountError.message("\(identifier) is not a raw disk image: its size is not a multiple of 512 bytes.")
        }
        return .image(url.path)
    }

    /// For a whole disk, the one partition worth mounting.
    private static func onlyVolume(on disk: Disk) throws -> Disk {
        let partitions = try DiskCatalog.partitions(of: disk)
        if partitions.isEmpty { return disk }
        let mountable = partitions.filter {
            $0.isMountable && $0.partitionType != "C12A7328-F81F-11D2-BA4B-00A0C93EC93B"
        }
        if mountable.count == 1 { return mountable[0] }
        let lines = (mountable.isEmpty ? partitions : mountable).map {
            "  \($0.bsdName)  \($0.typeDescription)" + ($0.name.map { " \"\($0)\"" } ?? "")
        }
        throw AnyMountError.message("\(disk.bsdName) has several partitions. Name one:\n" + lines.joined(separator: "\n"))
    }

    /// Lets macOS mount what it has a driver for. Returns nil if it has none.
    private static func mountNatively(_ target: Target, _ options: MountOptions) throws -> MountOutcome? {
        let result: CommandResult
        let filesystem: Filesystem
        let name: String
        switch target {
        case .disk(let disk):
            guard let kind = disk.filesystem, kind.engine == .native else { return nil }
            if let mountPoint = disk.mountPoint {
                throw AnyMountError.message("\(disk.bsdName) is already mounted at \(mountPoint).")
            }
            filesystem = kind
            name = disk.bsdName
            result = try runCommand(
                "/usr/sbin/diskutil",
                ["mount"] + (options.readOnly ? ["readOnly"] : []) + (options.browse ? [] : ["nobrowse"])
                    + (options.mountPoint.map { ["-mountPoint", $0] } ?? []) + [name])
        case .image(let path):
            guard let kind = Filesystem.detect(path: path), kind.engine == .native else { return nil }
            filesystem = kind
            let attached = try runCommand(
                "/usr/bin/hdiutil",
                ["attach", "-nomount", "-imagekey", "diskimage-class=CRawDiskImage"]
                    + (options.readOnly ? ["-readonly"] : []) + [path])
            guard attached.status == 0,
                let device = attached.output.split(whereSeparator: \.isWhitespace).first.map(String.init),
                let bsdName = DiskCatalog.bsdName(from: device)
            else { throw AnyMountError.message("macOS could not attach the image: \(attached.explanation)") }
            name = bsdName
            result = try runCommand(
                "/usr/sbin/diskutil",
                ["mount"] + (options.readOnly ? ["readOnly"] : []) + (options.browse ? [] : ["nobrowse"])
                    + (options.mountPoint.map { ["-mountPoint", $0] } ?? []) + [name])
            if result.status != 0 { try? detachImage(bsdName) }
        }
        guard result.status == 0, let mountPoint = try DiskCatalog.find(name).mountPoint else {
            throw AnyMountError.message("macOS could not mount \(target.description): \(result.explanation)")
        }
        return MountOutcome(
            mountPoint: mountPoint, typeDescription: filesystem.displayName, readOnly: options.readOnly, warnings: [])
    }

    private static func detachImage(_ bsdName: String) throws {
        let result = try runCommand("/usr/bin/hdiutil", ["detach", bsdName])
        guard result.status == 0 else { throw AnyMountError.message(result.explanation) }
    }

    private static func stop(_ session: Session, _ mount: ActiveMount, force: Bool) throws {
        let descriptor: Int32
        do { descriptor = try UnixSocket.connect(session.controlSocket) } catch {
            if session.root == Session.systemRoot, geteuid() != 0 {
                throw AnyMountError.message("\(mount.name) was mounted with sudo. Unmount it with sudo too.")
            }
            throw error
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: JSONEncoder().encode(ControlRequest(force: force)))
        shutdown(descriptor, SHUT_WR)
        let answer = handle.readDataToEndOfFile()
        guard let reply = try? JSONDecoder().decode(ControlReply.self, from: answer) else {
            // The process went away without a word; its lock tells the truth.
            if !session.isLive { return }
            throw AnyMountError.message("The process serving \(mount.name) did not answer.")
        }
        if reply.busy { throw AnyMountError.busy(mount.mountPoint) }
        if let error = reply.error { throw AnyMountError.message(error) }
    }
}

extension Filesystem {
    static func detect(path: String) -> Filesystem? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        return detect(fileDescriptor: descriptor)
    }
}
