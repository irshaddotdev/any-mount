import Foundation

/// Starts the background process that serves a mount.
enum ServerProcess {
    /// Inherited devices are placed from here up in the new process, each at
    /// its position in the list. A negative descriptor holds a place only.
    static let firstDescriptor: Int32 = 10

    static func start(_ configuration: ServerConfiguration, descriptors: [Int32]) async throws -> ActiveMount {
        let input = try JSONEncoder().encode(configuration)
        let session = Session(id: configuration.id)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try run(input, session: session, descriptors: descriptors) })
            }
        }
    }

    private static func run(_ input: Data, session: Session, descriptors: [Int32]) throws -> ActiveMount {
        try FileManager.default.createDirectory(
            at: session.logFile.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let log = open(session.logFile.path, O_CREAT | O_TRUNC | O_WRONLY | O_CLOEXEC, 0o600)
        guard log >= 0 else { throw systemError("Could not open \(session.logFile.path)") }
        defer { close(log) }
        let inputPipe = Pipe(), outputPipe = Pipe()

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inputPipe.fileHandleForReading.fileDescriptor, STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outputPipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, log, STDERR_FILENO)
        // Move devices clear of the target range first, so no copy overwrites
        // one that is still to be placed.
        var parked: [Int32] = []
        defer { parked.forEach { close($0) } }
        for (index, descriptor) in descriptors.enumerated() where descriptor >= 0 {
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, firstDescriptor + Int32(descriptors.count))
            guard copy >= 0 else { throw systemError("Could not pass on the disk") }
            parked.append(copy)
            posix_spawn_file_actions_adddup2(&actions, copy, firstDescriptor + Int32(index))
        }
        posix_spawn_file_actions_addchdir_np(&actions, "/")

        // A session of its own keeps it alive when the terminal closes, and it
        // inherits nothing but what is listed above.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let program = try helperPath()
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(program), strdup(MountServer.command), nil]
        defer { arguments.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, program, &actions, &attributes, &arguments, environ)
        guard status == 0 else { throw systemError("Could not start \(program)", status) }
        try inputPipe.fileHandleForReading.close()
        try outputPipe.fileHandleForWriting.close()
        try? inputPipe.fileHandleForWriting.write(contentsOf: input)
        try inputPipe.fileHandleForWriting.close()

        let answer = outputPipe.fileHandleForReading.readDataToEndOfFile()
        guard let reply = try? JSONDecoder().decode(ServerReply.self, from: answer) else {
            var code: Int32 = 0
            waitpid(pid, &code, 0)
            throw AnyMountError.message("The mount process stopped unexpectedly. See \(session.logFile.path).")
        }
        if reply.mount == nil {
            // Wait it out, so its lock is free before any second attempt.
            var code: Int32 = 0
            waitpid(pid, &code, 0)
        } else {
            // Reap it whenever it ends, for callers that live long, like the app.
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
            source.setEventHandler {
                var code: Int32 = 0
                waitpid(pid, &code, 0)
                source.cancel()
            }
            source.resume()
        }
        return try reply.result()
    }

    /// The signed command-line program, which alone may start virtual machines.
    private static func helperPath() throws -> String {
        let own = URL(fileURLWithPath: executablePath()).resolvingSymlinksInPath()
        if own.lastPathComponent == "anymount" { return own.path }
        let directory = own.deletingLastPathComponent()
        // In the app bundle it has a folder of its own, or beside us when developing.
        for candidate in ["../Helpers/anymount", "anymount"] {
            let path = directory.appending(path: candidate).standardizedFileURL.path
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        throw AnyMountError.message("The anymount program is missing. Reinstall AnyMount.")
    }
}
