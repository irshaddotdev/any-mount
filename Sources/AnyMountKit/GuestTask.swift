import Foundation

/// Boots a guest for one request, in this process, and shuts it down again.
enum GuestTask {
    static func run(_ request: GuestRequest, disks: [GuestDisk], memoryMiB: UInt64) async throws -> GuestResponse {
        // Kept only if something goes wrong.
        let session = Session(id: "task-\(getpid())")
        try FileManager.default.createDirectory(
            at: session.logFile.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard FileManager.default.createFile(
            atPath: session.logFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw systemError("Could not create \(session.logFile.path)") }
        let console = try FileHandle(forWritingTo: session.logFile)
        let vm = try GuestVM(image: GuestImage.locate(), disks: disks, memoryMiB: memoryMiB, console: console)
        let stopped = AsyncStream<Void> { continuation in
            vm.onStop = { error in
                if let error { try? console.write(contentsOf: Data("guest stopped: \(error)\n".utf8)) }
                continuation.finish()
            }
        }
        try await vm.start()
        let response: GuestResponse
        do {
            let client = try await GuestClient.connect(to: vm)
            response = try client.send(request)
            try client.powerOff()
        } catch {
            await vm.stop()
            throw error
        }
        try? FileManager.default.removeItem(at: session.logFile)
        for await _ in stopped {}
        return response
    }
}
