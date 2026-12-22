import Foundation
import Virtualization

enum UnixSocket {
    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw AnyMountError.message("The path \(path) is too long for a socket.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return address
    }

    private static func with<R>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> R) throws -> R {
        var address = try address(path)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func listen(_ path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw systemError("socket") }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        unlink(path)
        guard try with(path, { bind(descriptor, $0, $1) }) == 0, Darwin.listen(descriptor, 16) == 0 else {
            let error = systemError("Could not listen on \(path)")
            close(descriptor)
            throw error
        }
        chmod(path, 0o600)
        return descriptor
    }

    static func connect(_ path: String) throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw systemError("socket") }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        guard try with(path, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            let error = systemError("Could not connect to \(path)")
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// Accepts connections on a background thread until the socket closes.
    static func serve(_ listener: Int32, name: String, handler: @escaping (Int32) -> Void) {
        let thread = Thread {
            while true {
                let client = accept(listener, nil, nil)
                if client < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                var on: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                handler(client)
            }
        }
        thread.name = name
        thread.start()
    }
}

/// Carries connections from a unix socket on the Mac to a port in the guest.
/// The socket sits in a private folder, so other users cannot reach the disk.
final class SocketRelay {
    private let listener: Int32

    init(path: String, vm: GuestVM, port: UInt32) throws {
        listener = try UnixSocket.listen(path)
        UnixSocket.serve(listener, name: "relay.\(port)") { client in
            Task {
                do {
                    let connection = try await vm.connect(port: port)
                    Self.join(client, connection)
                } catch {
                    close(client)
                }
            }
        }
    }

    func stop() { close(listener) }

    private static func join(_ client: Int32, _ connection: VZVirtioSocketConnection) {
        let guest = connection.fileDescriptor
        let size = Int32(1 << 20)
        for descriptor in [client, guest] {
            for option in [SO_SNDBUF, SO_RCVBUF] {
                var value = size
                setsockopt(descriptor, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<Int32>.size))
            }
        }
        let group = DispatchGroup()
        for (source, destination) in [(client, guest), (guest, client)] {
            group.enter()
            let thread = Thread {
                pump(from: source, to: destination)
                // One side is finished, and NFS has no use for half a connection.
                shutdown(client, SHUT_RDWR)
                shutdown(guest, SHUT_RDWR)
                group.leave()
            }
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        group.notify(queue: .global()) {
            close(client)
            connection.close()
        }
    }

    private static func pump(from source: Int32, to destination: Int32) {
        let capacity = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16384)
        defer { buffer.deallocate() }
        while true {
            let count = read(source, buffer, capacity)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            var offset = 0
            while offset < count {
                let written = write(destination, buffer + offset, count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return }
                offset += written
            }
        }
    }
}
