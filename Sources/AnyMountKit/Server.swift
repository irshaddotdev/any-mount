import Foundation

/// What the background process needs to serve one mount. It arrives on standard
/// input so that a passphrase never appears in the process list.
struct ServerConfiguration: Codable {
    enum DiskSource: Codable {
        /// An inherited, already opened device.
        case device(bsdName: String, descriptor: Int32)
        case image(path: String)
    }

    var id: String
    var disks: [DiskSource]
    var guest: GuestImage
    var memoryMiB: UInt64
    var readOnly: Bool
    var sync: Bool
    var browse: Bool
    var mountPoint: String?
    var volume: String?
    var passphrase: String?
    /// The Mac user who should own files on filesystems without Unix owners.
    var uid: UInt32
    var gid: UInt32
    var ownerUID: UInt32
    var ownerGID: UInt32
}

/// The background process's one-time answer to whoever started it.
struct ServerReply: Codable {
    var mount: ActiveMount?
    var error: String?
    var code: String?
    var volumes: [GuestVolume]?

    init(mount: ActiveMount) { self.mount = mount }

    init(error: Error) {
        self.error = error.localizedDescription
        switch error as? AnyMountError {
        case .passphraseRequired: code = "passphrase-required"
        case .passphraseWrong: code = "passphrase-wrong"
        case .chooseVolume(let found): (code, volumes) = ("ambiguous", found)
        default: break
        }
    }

    func result() throws -> ActiveMount {
        if let mount { return mount }
        switch code {
        case "passphrase-required": throw AnyMountError.passphraseRequired
        case "passphrase-wrong": throw AnyMountError.passphraseWrong
        case "ambiguous": throw AnyMountError.chooseVolume(volumes ?? [])
        default: throw AnyMountError.message(error ?? "The mount failed.")
        }
    }
}

struct ControlRequest: Codable {
    var force: Bool
}

struct ControlReply: Codable {
    var error: String?
    var busy: Bool
}

/// Runs one guest and keeps its volume mounted until told to stop, the volume is
/// ejected, the disk is unplugged, or the guest dies.
public final class MountServer: @unchecked Sendable {
    private let configuration: ServerConfiguration
    private let session: Session
    private let lock: Int32
    private var vm: GuestVM!
    private var client: GuestClient!
    private var relays: [SocketRelay] = []
    private var reservation: DiskReservation?
    private var mountPoint: (path: String, created: Bool)?
    private var isMounted = false
    private var signalSources: [DispatchSourceSignal] = []
    private let gate = Gate()
    private let guestStopped = DispatchSemaphore(value: 0)

    /// Lets one shutdown attempt run at a time.
    private actor Gate {
        private var isClosing = false
        func enter() -> Bool {
            if isClosing { return false }
            isClosing = true
            return true
        }
        func leave() { isClosing = false }
    }

    /// The hidden argument that turns the command-line program into the server.
    public static let command = "__serve"

    /// Entry point of the background process. Call it from the main thread,
    /// outside any async context.
    public static func main() -> Never {
        signal(SIGPIPE, SIG_IGN)
        signal(SIGHUP, SIG_IGN)
        Task.detached {
            let reply: ServerReply
            var server: MountServer?
            do {
                let input = FileHandle.standardInput.readDataToEndOfFile()
                let configuration = try JSONDecoder().decode(ServerConfiguration.self, from: input)
                let session = Session(id: configuration.id)
                guard let lock = try session.acquire() else {
                    throw AnyMountError.message("This disk is already mounted by AnyMount.")
                }
                let created = MountServer(configuration: configuration, session: session, lock: lock)
                server = created
                reply = ServerReply(mount: try await created.start())
            } catch {
                log("mount failed: \(error.localizedDescription)")
                await server?.abandon()
                reply = ServerReply(error: error)
            }
            if let data = try? JSONEncoder().encode(reply) { try? writeAll(STDOUT_FILENO, data) }
            // Closing standard output tells the parent the answer is complete.
            let null = open("/dev/null", O_RDWR)
            dup2(null, STDOUT_FILENO)
            dup2(null, STDIN_FILENO)
            guard reply.mount != nil, let server else { exit(1) }
            server.watch()
        }
        dispatchMain()
    }

    private init(configuration: ServerConfiguration, session: Session, lock: Int32) {
        self.configuration = configuration
        self.session = session
        self.lock = lock
    }

    static func log(_ message: String) {
        FileHandle.standardError.write(Data("\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(message)\n".utf8))
    }

    private func start() async throws -> ActiveMount {
        var disks: [GuestDisk] = []
        var names: [String] = []
        var sources: [String] = []
        for disk in configuration.disks {
            switch disk {
            case .device(let bsdName, let descriptor):
                disks.append(.device(FileHandle(fileDescriptor: descriptor), readOnly: configuration.readOnly))
                names.append(bsdName)
                sources.append(bsdName)
            case .image(let path):
                disks.append(.image(URL(fileURLWithPath: path), readOnly: configuration.readOnly))
                sources.append(path)
            }
        }
        if !names.isEmpty {
            reservation = try DiskReservation(bsdNames: names) { [weak self] in
                self?.finishInBackground(
                    reason: "the disk was disconnected", mountIsGone: false, force: true,
                    patience: GuestClient.patienceWithoutDisk)
            }
        }

        vm = try GuestVM(
            image: configuration.guest, disks: disks, memoryMiB: configuration.memoryMiB,
            console: FileHandle.standardError)
        vm.onStop = { [guestStopped] error in
            if let error { Self.log("guest stopped: \(error.localizedDescription)") }
            guestStopped.signal()
        }
        Self.log("starting the guest")
        try await vm.start()
        client = try await GuestClient.connect(to: vm)
        Self.log("guest is ready")

        guard let result = try client.send(GuestRequest(
            op: "mount", volume: configuration.volume, readOnly: configuration.readOnly,
            sync: configuration.sync, passphrase: configuration.passphrase, uid: configuration.uid, gid: configuration.gid,
            ownerUID: configuration.ownerUID, ownerGID: configuration.ownerGID)).mount
        else { throw AnyMountError.message("The guest did not describe the volume it mounted.") }

        Self.log("guest mounted \(result.volume) (\(result.fsType))")
        relays = [
            try SocketRelay(path: session.nfsSocket, vm: vm, port: 2049),
            try SocketRelay(path: session.mountSocket, vm: vm, port: 20048),
        ]
        let fallbackName = Filesystem.displayName(guestType: result.fsType) + " Volume"
        let name = result.label.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName
        let target = try MountTable.prepare(requested: configuration.mountPoint, name: name)
        mountPoint = target
        try MountTable.mountNFS(
            sockets: session, at: target.path, readOnly: result.readOnly, browse: configuration.browse)
        isMounted = true

        let mount = ActiveMount(
            id: session.id, sources: sources, mountPoint: target.path, fsType: result.fsType, label: result.label,
            readOnly: result.readOnly, warnings: result.warnings ?? [], pid: getpid(), since: Date())
        try listenForCommands()
        try session.save(mount)
        Self.log("mounted \(sources.joined(separator: ", ")) at \(target.path)")
        return mount
    }

    /// Cleans up after a failed start.
    private func abandon() async {
        if isMounted, let mountPoint { try? MountTable.unmount(mountPoint.path, force: true) }
        await stopGuest()
        cleanUp()
    }

    // MARK: Running

    private func watch() {
        for number in [SIGTERM, SIGINT] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in
                self?.finishInBackground(reason: "asked to quit", mountIsGone: false, force: true)
            }
            source.resume()
            signalSources.append(source)
        }
        // Notice an eject from Finder, which only touches the Mac's side.
        Task.detached { [self] in
            while MountTable.mountPoints().contains(mountPoint!.path) {
                try? await Task.sleep(for: .seconds(1))
            }
            finishInBackground(reason: "the volume was ejected", mountIsGone: true, force: false)
        }
        // Notice a guest that crashed, and keep its clock right.
        Thread {
            while true {
                sleep(10)
                let now = Int64(Date().timeIntervalSince1970)
                do { try self.client.send(GuestRequest(op: "ping", time: now), timeout: GuestClient.patience) } catch {
                    self.finishInBackground(reason: "the guest stopped", mountIsGone: false, force: true)
                    return
                }
            }
        }.start()
    }

    private func listenForCommands() throws {
        let listener = try UnixSocket.listen(session.controlSocket)
        UnixSocket.serve(listener, name: "control") { client in
            let handle = FileHandle(fileDescriptor: client, closeOnDealloc: true)
            Task {
                guard let request = try? JSONDecoder().decode(ControlRequest.self, from: Self.readLine(handle))
                else { return }
                var reply = ControlReply(error: nil, busy: false)
                do {
                    try await self.finish(reason: "asked to unmount", mountIsGone: false, force: request.force)
                } catch {
                    reply.error = error.localizedDescription
                    if case .busy = error as? AnyMountError { reply.busy = true }
                }
                if let data = try? JSONEncoder().encode(reply) { try? handle.write(contentsOf: data) }
                if reply.error == nil { exit(0) }
            }
        }
    }

    /// Reads up to the end of the line. Waiting for the other side to finish
    /// sending is not enough: macOS sometimes loses that signal if it comes while
    /// the connection is still being accepted.
    private static func readLine(_ handle: FileHandle) throws -> Data {
        var line = Data()
        while !line.contains(0x0A), let more = try handle.read(upToCount: 1), !more.isEmpty { line += more }
        return line
    }

    // MARK: Stopping

    private func finishInBackground(
        reason: String, mountIsGone: Bool, force: Bool, patience: Int = GuestClient.patience
    ) {
        Task.detached {
            do {
                try await self.finish(reason: reason, mountIsGone: mountIsGone, force: force, patience: patience)
                exit(0)
            } catch {
                Self.log("could not stop (\(reason)): \(error.localizedDescription)")
            }
        }
    }

    /// Unmounts on the Mac first, which writes out everything it still holds,
    /// then lets the guest unmount cleanly and power off.
    private func finish(
        reason: String, mountIsGone: Bool, force: Bool, patience: Int = GuestClient.patience
    ) async throws {
        guard await gate.enter() else {
            // Another shutdown is under way, and it ends this process.
            throw AnyMountError.message("The volume is already being unmounted.")
        }
        if !mountIsGone, let mountPoint {
            do {
                try MountTable.unmount(mountPoint.path, force: force)
            } catch {
                await gate.leave()
                throw error
            }
        }
        Self.log("stopping: \(reason)")
        await stopGuest(patience: patience)
        cleanUp()
    }

    private func stopGuest(patience: Int = GuestClient.patience) async {
        guard let vm else { return }
        if vm.isRunning, let client {
            do {
                try client.powerOff(timeout: patience)
                let stopped = guestStopped
                let clean = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        continuation.resume(returning: stopped.wait(timeout: .now() + 20) == .success)
                    }
                }
                if clean { return }
                Self.log("the guest did not power off in time")
            } catch {
                Self.log("the guest did not shut down cleanly: \(error.localizedDescription)")
            }
        }
        await vm.stop()
    }

    private func cleanUp() {
        relays.forEach { $0.stop() }
        if let mountPoint, mountPoint.created { rmdir(mountPoint.path) }
        reservation?.release()
        session.remove()
        close(lock)
    }
}
