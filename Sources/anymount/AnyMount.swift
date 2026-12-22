import AnyMountKit
import ArgumentParser
import Foundation

struct AnyMount: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "anymount",
        abstract: "Mount Windows and Linux disks on a Mac.",
        discussion: """
            NTFS, ext2/3/4, Btrfs, XFS, F2FS, JFS, NILFS2 and more, including LUKS, BitLocker, LVM and \
            Linux RAID, open through the real Linux drivers in a small, isolated virtual machine. FAT, \
            FAT32 and exFAT use macOS's own drivers.
            """,
        version: "0.1.0",
        subcommands: [List.self, Mount.self, Unmount.self, Check.self, Create.self],
        defaultSubcommand: List.self
    )
}

struct List: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show disks and what is mounted.")

    @Flag(name: .shortAndLong, help: "Include internal disks and partitions that cannot be mounted.")
    var all = false

    func run() throws {
        let active = MountManager.activeMounts()
        let disks = try DiskCatalog.all()
        var rows: [[String]] = []
        for disk in disks {
            let mount = active.first { $0.sources.contains(disk.bsdName) }
            let hasPartitions = disks.contains { $0.bsdName != disk.bsdName && $0.wholeDiskName == disk.bsdName }
            if !all, mount == nil, disk.isInternal || hasPartitions || !disk.isMountable || disk.isSystemImage { continue }
            rows.append([
                disk.bsdName, disk.size.formatted(.byteCount(style: .file)),
                mount?.typeDescription ?? disk.typeDescription, mount?.label ?? disk.name ?? "-",
                status(mountPoint: mount?.mountPoint ?? disk.mountPoint, readOnly: mount?.readOnly),
            ])
        }
        for mount in active {
            for image in mount.sources where image.hasPrefix("/") {
                rows.append([
                    URL(fileURLWithPath: image).lastPathComponent, "-", mount.typeDescription, mount.label ?? "-",
                    status(mountPoint: mount.mountPoint, readOnly: mount.readOnly),
                ])
            }
        }
        if rows.isEmpty {
            print("No external disks found. Use --all to include internal ones.")
            return
        }
        printTable([["DISK", "SIZE", "TYPE", "NAME", "STATUS"]] + rows)
    }

    private func status(mountPoint: String?, readOnly: Bool?) -> String {
        guard let mountPoint else { return "not mounted" }
        return mountPoint + (readOnly == true ? " (read-only)" : "")
    }

    private func printTable(_ rows: [[String]]) {
        let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        for row in rows {
            let cells = row.enumerated().map { index, cell in
                index == row.count - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }
            print(cells.joined(separator: "  "))
        }
    }
}

struct Mount: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Mount a disk, partition or disk image.",
        discussion: """
            Examples:
              anymount mount disk4s1
              anymount mount disk4s1 --read-only
              anymount mount linux.img --at ~/linux
              anymount mount disk4s2 disk5s2      (members of one RAID array or Btrfs volume)
            """)

    @Argument(help: "A disk identifier such as disk4s1, or a raw disk image file.")
    var target: [String]

    @Flag(name: .shortAndLong, help: "Do not allow changes to the disk.")
    var readOnly = false

    @Option(name: .customLong("at"), help: "Folder to mount on. The default is ~/Volumes/NAME.")
    var mountPoint: String?

    @Option(help: "Which volume to mount if the disk holds several.")
    var volume: String?

    @Option(help: ArgumentHelp(
        "Act as this Unix user on Linux filesystems, so new files belong to it. The default is root.",
        valueName: "uid[:gid]"))
    var owner: String?

    @Flag(help: "Finish writing each change to the disk before continuing. Safer if it may be unplugged, but slow.")
    var sync = false

    @Flag(help: "Keep the volume out of Finder's sidebar and desktop.")
    var noBrowse = false

    @Flag(help: "Use the Linux driver even if macOS supports the filesystem.")
    var linux = false

    @Flag(help: "Read the passphrase of an encrypted volume from standard input.")
    var passphraseStdin = false

    func run() async throws {
        var options = MountOptions()
        options.readOnly = readOnly
        options.mountPoint = mountPoint
        options.volume = volume
        options.browse = !noBrowse
        options.sync = sync
        options.forceLinux = linux
        if let owner { options.owner = try parseOwner(owner) }

        let outcome = try await MountManager.mount(target, options: options) { isRetry in
            if passphraseStdin { return isRetry ? nil : readLine(strippingNewline: true) }
            if isRetry { print("The passphrase is not correct.") }
            return try askForPassphrase("Passphrase: ")
        }
        for warning in outcome.warnings { printError("Note: \(warning)") }
        let access = outcome.readOnly ? ", read-only" : ""
        print("Mounted \(outcome.typeDescription) at \(outcome.mountPoint)\(access)")
    }

    private func parseOwner(_ text: String) throws -> (uid: UInt32, gid: UInt32) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { UInt32($0) }
        guard let uid = parts[0], parts.count <= 2, let gid = parts.count == 2 ? parts[1] : uid else {
            throw ValidationError("--owner takes a number such as 1000 or 1000:1000.")
        }
        return (uid, gid)
    }
}

struct Unmount: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Unmount a volume so its disk can be unplugged.", aliases: ["umount"])

    @Argument(help: "A disk identifier, image file, mount point or volume name.")
    var target: [String] = []

    @Flag(name: .shortAndLong, help: "Unmount even if files are open. Unsaved changes in programs are lost.")
    var force = false

    @Flag(name: .shortAndLong, help: "Also eject the disk.")
    var eject = false

    @Flag(help: "Unmount everything AnyMount has mounted.")
    var all = false

    func validate() throws {
        if target.isEmpty != all { throw ValidationError("Name what to unmount, or use --all.") }
    }

    func run() throws {
        let targets = all ? MountManager.activeMounts().map(\.mountPoint) : target
        for target in targets {
            try MountManager.unmount(target, force: force, eject: eject)
            print("Unmounted \(target)")
        }
    }
}

struct Check: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Look for damage on an unmounted volume, without changing it.")

    @Argument(help: "A disk identifier or image file.")
    var target: [String]

    @Option(help: "Which volume to check if the disk holds several.")
    var volume: String?

    @Flag(help: "Read the passphrase of an encrypted volume from standard input.")
    var passphraseStdin = false

    func run() async throws {
        let result = try await MountManager.check(target, volume: volume) {
            passphraseStdin ? readLine(strippingNewline: true) : try askForPassphrase("Passphrase: ")
        }
        print(result.report)
        guard result.clean else {
            printError("\nThe checker reported problems.")
            throw ExitCode(2)
        }
        print("\nNo problems found.")
    }
}

struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Create a formatted disk image file.",
        discussion: "Formats: \(ImageCreator.formats.joined(separator: ", ")). Never touches physical disks.")

    @Argument(help: "The image file to create. It must not exist yet.")
    var path: String

    @Option(name: .shortAndLong, help: "Size, for example 500m or 8g.")
    var size: String

    @Option(name: .customLong("fs"), help: "The filesystem to create.")
    var format: String

    @Option(name: .shortAndLong, help: "The volume's name.")
    var label = "Untitled"

    @Flag(help: "Encrypt the volume with LUKS.")
    var encrypt = false

    @Flag(help: "Read the passphrase from standard input.")
    var passphraseStdin = false

    func run() async throws {
        guard let bytes = parseSize(size) else { throw ValidationError("\(size) is not a size such as 500m or 8g.") }
        var passphrase: String?
        if encrypt {
            passphrase = passphraseStdin ? readLine(strippingNewline: true) : try askForPassphrase("New passphrase: ")
            if !passphraseStdin, try askForPassphrase("Repeat it: ") != passphrase {
                throw ValidationError("The passphrases do not match.")
            }
            guard passphrase?.isEmpty == false else { throw ValidationError("The passphrase is empty.") }
        }
        try await ImageCreator.create(path: path, size: bytes, format: format, label: label, passphrase: passphrase)
        print("Created \(path)")
    }

    private func parseSize(_ text: String) -> Int64? {
        let units: [Character: Int64] = ["k": 1 << 10, "m": 1 << 20, "g": 1 << 30, "t": 1 << 40]
        let lowered = text.lowercased()
        guard let last = lowered.last else { return nil }
        let unit = units[last]
        guard let number = Int64(unit == nil ? lowered : String(lowered.dropLast())), number > 0 else { return nil }
        let (bytes, overflow) = number.multipliedReportingOverflow(by: unit ?? 1)
        return overflow ? nil : bytes
    }
}

func printError(_ message: String) { FileHandle.standardError.write(Data((message + "\n").utf8)) }

func askForPassphrase(_ prompt: String) throws -> String? {
    guard isatty(STDIN_FILENO) == 1 else {
        throw ValidationError("The volume is encrypted. Use --passphrase-stdin to supply its passphrase.")
    }
    var buffer = [CChar](repeating: 0, count: 1024)
    guard let answer = readpassphrase(prompt, &buffer, buffer.count, 0) else { return nil }
    defer { memset_s(&buffer, buffer.count, 0, buffer.count) }
    return String(cString: answer)
}
