import Foundation

/// Opens raw disks. Attached images and root need nothing special; for a
/// physical disk macOS's own `authopen` asks for an administrator and hands
/// back just the open file, so AnyMount itself never runs as root.
enum DeviceAccess {
    static func open(_ path: String, readOnly: Bool) throws -> Int32 {
        let flags = readOnly ? O_RDONLY : O_RDWR
        let descriptor = Darwin.open(path, flags | O_CLOEXEC)
        if descriptor >= 0 { return descriptor }
        let code = errno
        switch code {
        case EACCES where geteuid() != 0:
            return try openWithAuthorization(path, flags: flags)
        case EPERM:
            throw AnyMountError.message(
                """
                macOS blocked access to \(path). Allow your terminal (or AnyMount) under System Settings > \
                Privacy & Security > Full Disk Access, then try again.
                """)
        case EBUSY:
            throw AnyMountError.message("\(path) is in use by another program.")
        case EROFS:
            throw AnyMountError.message("\(path) is write-protected. Try again with --read-only.")
        default:
            throw systemError("Could not open \(path)", code)
        }
    }

    /// `helper` can be replaced in tests; the real one shows a password dialog.
    static func openWithAuthorization(
        _ path: String, flags: Int32, helper: String = "/usr/libexec/authopen"
    ) throws -> Int32 {
        var sockets: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw systemError("socketpair") }
        for socket in sockets { _ = fcntl(socket, F_SETFD, FD_CLOEXEC) }
        let receiver = sockets[0], sender = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: false)
        defer { close(receiver) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: helper)
        process.arguments = ["-stdoutpipe", "-o", String(flags), path]
        process.standardOutput = sender
        let errors = Pipe()
        process.standardError = errors
        do { try process.run() } catch {
            close(sockets[1])
            throw error
        }
        close(sockets[1])
        let descriptor = receiveDescriptor(from: receiver)
        let explanation = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        guard let descriptor else {
            let detail = explanation.isEmpty ? "" : " (\(explanation))"
            throw AnyMountError.message("Administrator approval is needed to open \(path).\(detail)")
        }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        return descriptor
    }

    /// Receives one file descriptor sent as SCM_RIGHTS, or nil if the sender
    /// closed without sending one.
    private static func receiveDescriptor(from socket: Int32) -> Int32? {
        // cmsghdr (12 bytes) followed by one Int32.
        let headerSize = MemoryLayout<cmsghdr>.size
        var control = [UInt8](repeating: 0, count: headerSize + MemoryLayout<Int32>.size)
        var payload = [UInt8](repeating: 0, count: 64)
        return control.withUnsafeMutableBytes { control -> Int32? in
            payload.withUnsafeMutableBytes { payload -> Int32? in
                var vector = iovec(iov_base: payload.baseAddress, iov_len: payload.count)
                return withUnsafeMutablePointer(to: &vector) { vector -> Int32? in
                    var message = msghdr()
                    message.msg_iov = vector
                    message.msg_iovlen = 1
                    message.msg_control = control.baseAddress
                    message.msg_controllen = socklen_t(control.count)
                    var received: Int
                    repeat { received = recvmsg(socket, &message, 0) } while received < 0 && errno == EINTR
                    guard received >= 0, Int(message.msg_controllen) >= control.count else { return nil }
                    let header = control.loadUnaligned(as: cmsghdr.self)
                    guard header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS else { return nil }
                    return control.loadUnaligned(fromByteOffset: headerSize, as: Int32.self)
                }
            }
        }
    }
}
