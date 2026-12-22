import CryptoKit
import Foundation

/// A volume AnyMount has mounted through the guest.
public struct ActiveMount: Codable, Sendable, Identifiable, Equatable {
    public var id: String
    /// Disk identifiers or image paths.
    public var sources: [String]
    public var mountPoint: String
    public var fsType: String
    public var label: String?
    public var readOnly: Bool
    public var warnings: [String]
    public var pid: Int32
    public var since: Date

    public var typeDescription: String { Filesystem.displayName(guestType: fsType) }
    public var name: String { URL(fileURLWithPath: mountPoint).lastPathComponent }
}

/// The on-disk home of one mount: its sockets, state and lock.
struct Session {
    let id: String
    let root: URL

    var directory: URL { root.appending(path: "run/\(id)") }
    var nfsSocket: String { directory.appending(path: "nfs.sock").path }
    var mountSocket: String { directory.appending(path: "mount.sock").path }
    var controlSocket: String { directory.appending(path: "control.sock").path }
    var stateFile: URL { directory.appending(path: "state.json") }
    var lockFile: URL { directory.appending(path: "lock") }
    var logFile: URL { root.appending(path: "logs/\(id).log") }

    static let systemRoot = URL(fileURLWithPath: "/var/run/anymount")
    static var userRoot: URL { URL(fileURLWithPath: NSHomeDirectory()).appending(path: ".anymount") }
    /// Where this user's mounts live. Mounts made with sudo are kept apart.
    static var currentRoot: URL { geteuid() == 0 ? systemRoot : userRoot }

    init(id: String, root: URL = Session.currentRoot) {
        self.id = id
        self.root = root
    }

    static func identifier(forImage path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8)).prefix(6)
        return "image-" + digest.map { String(format: "%02x", $0) }.joined()
    }

    func prepare() throws {
        // Root's folder is readable so "anymount list" works without sudo; the
        // sockets inside are not.
        let mode = geteuid() == 0 ? 0o755 : 0o700
        for url in [root, root.appending(path: "logs"), root.appending(path: "run"), directory] {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
        }
    }

    /// Takes the lock that marks this mount as live. The kernel drops it when
    /// the process ends, however it ends. Returns nil if another holds it.
    func acquire() throws -> Int32? {
        try prepare()
        let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw systemError("Could not open \(lockFile.path)") }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            try? FileManager.default.removeItem(at: stateFile)  // left by a crash
            return descriptor
        }
        close(descriptor)
        return nil
    }

    var isLive: Bool {
        let descriptor = open(lockFile.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_SH | LOCK_NB) == 0 {
            flock(descriptor, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    func save(_ mount: ActiveMount) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(mount).write(to: stateFile, options: .atomic)
    }

    func load() -> ActiveMount? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: stateFile)).flatMap { try? decoder.decode(ActiveMount.self, from: $0) }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    /// Every live mount, this user's and root's.
    static func live() -> [(session: Session, mount: ActiveMount)] {
        var out: [(Session, ActiveMount)] = []
        for root in [userRoot, systemRoot] {
            let run = root.appending(path: "run").path
            for id in (try? FileManager.default.contentsOfDirectory(atPath: run)) ?? [] {
                let session = Session(id: id, root: root)
                if session.isLive, let mount = session.load() { out.append((session, mount)) }
            }
        }
        return out.sorted { $0.1.since < $1.1.since }
    }
}
