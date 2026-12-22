import Foundation

/// Boots a guest for one request, in this process, and shuts it down again.
enum GuestTask {
    static func run(_ request: GuestRequest, disks: [GuestDisk], memoryMiB: UInt64) async throws -> GuestResponse {
        let console = FileHandle(forWritingAtPath: "/dev/null")!
        let vm = try GuestVM(image: GuestImage.locate(), disks: disks, memoryMiB: memoryMiB, console: console)
        let stopped = AsyncStream<Void> { continuation in vm.onStop = { _ in continuation.finish() } }
        try await vm.start()
        let response: GuestResponse
        do {
            let client = try await GuestClient.connect(to: vm)
            response = try client.send(request)
            try client.send(GuestRequest(op: "poweroff"))
        } catch {
            await vm.stop()
            throw error
        }
        for await _ in stopped {}
        return response
    }
}
