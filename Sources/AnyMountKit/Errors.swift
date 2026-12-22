import Foundation

/// A volume found inside a disk that holds more than one.
public struct GuestVolume: Codable, Sendable, Equatable {
    public var name: String
    public var fsType: String
    public var label: String?
    public var uuid: String?
    public var encrypted: Bool?
}

public enum AnyMountError: LocalizedError {
    case message(String)
    case passphraseRequired
    case passphraseWrong
    case chooseVolume([GuestVolume])
    case busy(String)

    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .passphraseRequired: return "This volume is encrypted. A passphrase is needed."
        case .passphraseWrong: return "The passphrase is not correct."
        case .busy(let path):
            return "\(path) is in use. Close anything open on it and try again, or force it with --force."
        case .chooseVolume(let volumes):
            let lines = volumes.map { volume in
                let label = volume.label.map { " \"\($0)\"" } ?? ""
                return "  \(volume.name)  \(Filesystem.displayName(guestType: volume.fsType))\(label)"
            }
            return "This disk holds more than one volume. Choose one with --volume:\n" + lines.joined(separator: "\n")
        }
    }
}

func systemError(_ action: String, _ code: Int32 = errno) -> AnyMountError {
    .message("\(action): \(String(cString: strerror(code)))")
}
