import Foundation

/// The absolute path with symlinks resolved, exactly as the kernel's mount table
/// spells it. Foundation's equivalents drop a leading "/private".
func realPath(_ path: String) -> String {
    if let resolved = realpath(path, nil) {
        defer { free(resolved) }
        return String(cString: resolved)
    }
    // The last part may not exist yet.
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().path
    guard parent != url.path, parent != "/" else { return url.path }
    return realPath(parent) + "/" + url.lastPathComponent
}

/// Reads and changes the Mac's own mount table.
enum MountTable {
    /// Mount points known to the kernel, without touching the filesystems, so
    /// an unresponsive one cannot block the caller.
    static func mountPoints() -> Set<String> {
        let expected = getfsstat(nil, 0, MNT_NOWAIT)
        guard expected > 0 else { return [] }
        let capacity = Int(expected) + 8  // room for mounts that appear in between
        let entries = UnsafeMutablePointer<statfs>.allocate(capacity: capacity)
        defer { entries.deallocate() }
        let count = getfsstat(entries, Int32(capacity * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return Set((0..<Int(max(count, 0))).map { index in
            withUnsafeBytes(of: entries[index].f_mntonname) {
                String(cString: $0.bindMemory(to: CChar.self).baseAddress!)
            }
        })
    }

    static func isReadOnly(_ mountPoint: String) -> Bool {
        var info = statfs()
        return statfs(mountPoint, &info) == 0 && info.f_flags & UInt32(MNT_RDONLY) != 0
    }

    /// Mounts the guest's export through its two unix sockets.
    static func mountNFS(sockets: Session, at mountPoint: String, readOnly: Bool, browse: Bool) throws {
        var options = [
            "vers=3", "proto=ticotsord", "port=\(sockets.nfsSocket)", "mountport=\(sockets.mountSocket)",
            // The guest has a single client, so locks can stay on the Mac.
            "locallocks",
            // Windows and Linux store composed names; macOS programs often send decomposed ones.
            "nfc",
            "rsize=1048576", "wsize=1048576", "readahead=32",
            // Wait out a slow disk, but let go if the guest is really gone.
            "hard", "intr", "deadtimeout=60",
            "nosuid", "nodev", "noowners",
        ]
        if readOnly { options.append("rdonly") }
        if !browse { options.append("nobrowse") }
        let result = try runCommand("/sbin/mount_nfs", ["-o", options.joined(separator: ","), "<\(sockets.nfsSocket)>:/mnt", mountPoint])
        guard result.status == 0 else {
            throw AnyMountError.message("macOS could not mount the volume at \(mountPoint): \(result.explanation)")
        }
    }

    static func unmount(_ mountPoint: String, force: Bool) throws {
        // macOS looks at new volumes in the background, which can keep one busy
        // for a moment after every program is done with it.
        let attempts = 20
        for attempt in 1...attempts {
            if Darwin.unmount(mountPoint, force ? MNT_FORCE : 0) == 0 {
                if attempt > 1 { MountServer.log("unmounted at attempt \(attempt)") }
                return
            }
            switch errno {
            case EBUSY where attempt < attempts && !force: usleep(100_000)
            case EBUSY: throw AnyMountError.busy(mountPoint)
            case EINVAL, ENOENT: return  // no longer mounted
            default: throw systemError("Could not unmount \(mountPoint)")
            }
        }
    }

    /// Picks and creates a folder to mount on. Returns whether it was created.
    static func prepare(requested: String?, name: String) throws -> (path: String, created: Bool) {
        let manager = FileManager.default
        if let requested {
            let path = realPath(requested)
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else { throw AnyMountError.message("\(path) is not a folder.") }
                guard !mountPoints().contains(path) else {
                    throw AnyMountError.message("Something is already mounted at \(path).")
                }
                guard try manager.contentsOfDirectory(atPath: path).isEmpty else {
                    throw AnyMountError.message("\(path) is not empty.")
                }
                return (path, false)
            }
            try manager.createDirectory(atPath: path, withIntermediateDirectories: true)
            return (realPath(path), true)
        }
        // Only root may create folders in /Volumes.
        let folder = geteuid() == 0 ? "/Volumes" : NSHomeDirectory() + "/Volumes"
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let parent = realPath(folder)
        let base = safeName(name)
        for suffix in 0..<100 {
            let path = "\(parent)/\(base)" + (suffix == 0 ? "" : " \(suffix)")
            // mkdir rather than a check first, so two mounts cannot pick the same name.
            if mkdir(path, 0o755) == 0 { return (path, true) }
            if errno == EEXIST {
                // Reuse an empty leftover folder that nothing is mounted on.
                if !mountPoints().contains(path), rmdir(path) == 0, mkdir(path, 0o755) == 0 { return (path, true) }
                continue
            }
            throw systemError("Could not create \(path)")
        }
        throw AnyMountError.message("Could not find a free name for \"\(base)\" in \(parent).")
    }

    /// Volume labels come from the disk, so they must not steer the path.
    static func safeName(_ label: String) -> String {
        let cleaned = label.unicodeScalars.map { scalar -> Character in
            scalar == "/" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F ? "-" : Character(scalar)
        }
        var name = String(cleaned).trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        while name.utf8.count > 200 { name.removeLast() }
        return name.isEmpty ? "Untitled" : name
    }
}
