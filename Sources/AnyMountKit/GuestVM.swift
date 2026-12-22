import Foundation
import Virtualization

/// Where the guest's kernel and root filesystem live.
public struct GuestImage: Codable, Sendable {
    var kernel: URL
    var initrd: URL

    /// Looks beside the running program, inside an app bundle, and in a
    /// development checkout.
    public static func locate() throws -> GuestImage {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["ANYMOUNT_GUEST_DIR"] {
            candidates.append(URL(fileURLWithPath: override))
        }
        let executable = URL(fileURLWithPath: executablePath()).resolvingSymlinksInPath()
        let directory = executable.deletingLastPathComponent()
        candidates.append(directory.appending(path: "../Resources/guest"))
        candidates.append(directory.appending(path: "../share/anymount/guest"))
        candidates.append(directory.appending(path: "guest"))
        for url in candidates {
            let url = url.standardizedFileURL
            let image = GuestImage(kernel: url.appending(path: "kernel"), initrd: url.appending(path: "initrd"))
            if FileManager.default.fileExists(atPath: image.kernel.path),
                FileManager.default.fileExists(atPath: image.initrd.path)
            {
                return image
            }
        }
        throw AnyMountError.message("The AnyMount guest image is missing. Run \"make\" in the project folder.")
    }
}

/// The running program's path, whatever it was started as.
func executablePath() -> String {
    var size: UInt32 = 0
    _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    _NSGetExecutablePath(&buffer, &size)
    return String(cString: buffer)
}

/// A disk handed to the guest.
enum GuestDisk {
    case device(FileHandle, readOnly: Bool)
    case image(URL, readOnly: Bool)
}

/// A minimal Linux virtual machine: disks and a private socket to the host,
/// no network.
final class GuestVM: NSObject, VZVirtualMachineDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "anymount.vm")
    private let machine: VZVirtualMachine
    /// Called once, on an arbitrary queue, when the guest is gone.
    var onStop: ((Error?) -> Void)?

    static let memoryMiB: UInt64 = 1024
    /// Opening a LUKS2 volume takes up to 1 GiB by design.
    static let encryptedMemoryMiB: UInt64 = 3072

    init(image: GuestImage, disks: [GuestDisk], memoryMiB: UInt64, console: FileHandle) throws {
        guard VZVirtualMachine.isSupported else {
            throw AnyMountError.message("This Mac cannot run virtual machines, which AnyMount needs for this filesystem.")
        }
        let configuration = VZVirtualMachineConfiguration()
        let bootLoader = VZLinuxBootLoader(kernelURL: image.kernel)
        bootLoader.initialRamdiskURL = image.initrd
        // On a panic, restart at once; the host notices its connection drop.
        bootLoader.commandLine = "console=hvc0 quiet loglevel=4 panic=-1 init=/init"
        configuration.bootLoader = bootLoader
        configuration.cpuCount = min(max(2, VZVirtualMachineConfiguration.minimumAllowedCPUCount),
                                     VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        configuration.memorySize = memoryMiB << 20
        configuration.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        configuration.socketDevices = [VZVirtioSocketDeviceConfiguration()]
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(fileHandleForReading: nil, fileHandleForWriting: console)
        configuration.serialPorts = [serial]
        configuration.storageDevices = try disks.map { disk in
            let attachment: VZStorageDeviceAttachment
            switch disk {
            case .device(let handle, let readOnly):
                attachment = try VZDiskBlockDeviceStorageDeviceAttachment(
                    fileHandle: handle, readOnly: readOnly, synchronizationMode: .full)
            case .image(let url, let readOnly):
                attachment = try VZDiskImageStorageDeviceAttachment(
                    url: url, readOnly: readOnly, cachingMode: .automatic, synchronizationMode: .full)
            }
            return VZVirtioBlockDeviceConfiguration(attachment: attachment)
        }
        try configuration.validate()
        machine = VZVirtualMachine(configuration: configuration, queue: queue)
        super.init()
        queue.sync { machine.delegate = self }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { self.machine.start { continuation.resume(with: $0) } }
        }
    }

    /// Connects to a port the guest is listening on.
    func connect(port: UInt32) async throws -> VZVirtioSocketConnection {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard let device = self.machine.socketDevices.first as? VZVirtioSocketDevice else {
                    continuation.resume(throwing: AnyMountError.message("The guest has no socket device."))
                    return
                }
                device.connect(toPort: port) { continuation.resume(with: $0) }
            }
        }
    }

    /// Pulls the plug. Only for a guest that did not shut down by itself.
    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard self.machine.canStop else {
                    continuation.resume()
                    return
                }
                self.machine.stop { _ in continuation.resume() }
            }
        }
    }

    var isRunning: Bool { queue.sync { machine.state == .running || machine.state == .starting } }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) { onStop?(nil) }
    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { onStop?(error) }
}
