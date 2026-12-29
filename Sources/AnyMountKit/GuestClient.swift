import Foundation
import Virtualization

struct GuestRequest: Codable {
    var op: String
    var volume: String?
    var fsType: String?
    var readOnly: Bool?
    var sync: Bool?
    var passphrase: String?
    var label: String?
    var uid: UInt32?
    var gid: UInt32?
    var ownerUID: UInt32?
    var ownerGID: UInt32?
    var time: Int64?
}

struct GuestMount: Codable {
    var volume: String
    var fsType: String
    var label: String?
    var readOnly: Bool
    var warnings: [String]?
}

/// What a filesystem's own checker found.
public struct CheckResult: Codable, Sendable {
    public var fsType: String
    public var clean: Bool
    public var report: String
}

struct GuestResponse: Codable {
    var ok: Bool
    var code: String?
    var error: String?
    var volumes: [GuestVolume]?
    var mount: GuestMount?
    var check: CheckResult?
}

/// Speaks the agent's control protocol: one JSON object per line each way.
final class GuestClient: @unchecked Sendable {
    private let connection: VZVirtioSocketConnection
    private let lock = NSLock()
    private var pending = Data()

    /// How long a guest may keep quiet before it counts as hung. Generous,
    /// because giving up on a healthy one interrupts work on the volume.
    static let patience = 120

    /// The same once its disk is gone. ZFS would wait for the disk to come back.
    static let patienceWithoutDisk = 5

    private init(connection: VZVirtioSocketConnection) { self.connection = connection }

    /// Waits for the agent to come up.
    static func connect(to vm: GuestVM, timeout: TimeInterval = 30) async throws -> GuestClient {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while true {
            do {
                return GuestClient(connection: try await vm.connect(port: 1024))
            } catch {
                guard vm.isRunning, Date() < deadline else {
                    throw AnyMountError.message("The Linux guest did not start: \(error.localizedDescription)")
                }
                try await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    /// Sends a request and blocks until the agent answers. Recovery of a large
    /// damaged volume can take minutes, so by default it waits as long as the
    /// guest is alive.
    @discardableResult
    func send(_ request: GuestRequest, timeout seconds: Int = 0) throws -> GuestResponse {
        lock.lock()
        defer { lock.unlock() }
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(
            connection.fileDescriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        try writeAll(connection.fileDescriptor, line)
        let response = try JSONDecoder().decode(GuestResponse.self, from: readLine())
        if response.ok { return response }
        switch response.code {
        case "passphrase-required": throw AnyMountError.passphraseRequired
        case "passphrase-wrong": throw AnyMountError.passphraseWrong
        case "ambiguous" where !(response.volumes ?? []).isEmpty:
            throw AnyMountError.chooseVolume(response.volumes ?? [])
        default: throw AnyMountError.message(response.error ?? "The guest reported an unknown error.")
        }
    }

    /// Has the guest unmount and switch off. It waits for this side to hang up,
    /// so the answer always arrives.
    func powerOff(timeout seconds: Int = GuestClient.patience) throws {
        try send(GuestRequest(op: "poweroff"), timeout: seconds)
        connection.close()
    }

    private func readLine() throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            if let end = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[(end + 1)...])
                return Data(line)
            }
            let count = read(connection.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw AnyMountError.message("The Linux guest stopped unexpectedly.") }
            pending.append(contentsOf: buffer[0..<count])
        }
    }
}

func writeAll(_ descriptor: Int32, _ data: Data) throws {
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw systemError("write")
            }
            offset += count
        }
    }
}
