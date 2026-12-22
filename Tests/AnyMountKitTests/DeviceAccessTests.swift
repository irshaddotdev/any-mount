import Foundation
import Testing

@testable import AnyMountKit

/// Uses stand-ins for macOS's authopen, which would ask for a password.
@Suite struct AuthorizedOpening {
    private func helper(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "authopen-\(UUID().uuidString)")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func receivesTheOpenedFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "disk-\(UUID().uuidString)")
        try "contents".write(to: file, atomically: true, encoding: .utf8)
        // Checks the arguments too: -stdoutpipe -o FLAGS PATH.
        let script = """
            [ "$1 $2 $3" = "-stdoutpipe -o 2" ] || { echo "bad arguments: $*" >&2; exit 1; }
            exec /usr/bin/python3 -c 'import os, socket, sys
            socket.send_fds(socket.socket(fileno=1), [b"x"], [os.open(sys.argv[1], os.O_RDWR)])' "$4"
            """
        let program = try helper(script)
        defer { for url in [file, program] { try? FileManager.default.removeItem(at: url) } }

        let descriptor = try DeviceAccess.openWithAuthorization(file.path, flags: O_RDWR, helper: program.path)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        #expect(try handle.readToEnd() == Data("contents".utf8))
        #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(descriptor, F_GETFL) & O_ACCMODE == O_RDWR)
    }

    @Test func reportsARefusal() throws {
        let program = try helper("echo 'authorization denied' >&2; exit 1")
        defer { try? FileManager.default.removeItem(at: program) }
        let error = #expect(throws: AnyMountError.self) {
            try DeviceAccess.openWithAuthorization("/dev/rdisk99", flags: O_RDONLY, helper: program.path)
        }
        #expect(error?.localizedDescription.contains("authorization denied") == true)
    }
}
