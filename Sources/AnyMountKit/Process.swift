import Foundation

struct CommandResult {
    var status: Int32
    var output: String
    var error: String
    /// Whichever stream explains a failure.
    var explanation: String {
        let text = error.isEmpty ? output : error
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Runs a system tool and collects what it prints.
func runCommand(_ path: String, _ arguments: [String]) throws -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let output = Pipe(), error = Pipe()
    process.standardOutput = output
    process.standardError = error
    try process.run()
    // Drain both pipes at once so neither can fill and stall the tool.
    var errorData = Data()
    let group = DispatchGroup()
    DispatchQueue.global().async(group: group) {
        errorData = error.fileHandleForReading.readDataToEndOfFile()
    }
    let outputData = output.fileHandleForReading.readDataToEndOfFile()
    group.wait()
    process.waitUntilExit()
    return CommandResult(
        status: process.terminationStatus,
        output: String(decoding: outputData, as: UTF8.self),
        error: String(decoding: errorData, as: UTF8.self)
    )
}
