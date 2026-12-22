import Foundation

/// A volume found inside a disk that holds more than one.
public struct GuestVolume: Codable, Sendable, Equatable {
    public var name: String
    public var fsType: String
    public var label: String?
    public var uuid: String?
    public var encrypted: Bool?

    /// Its type and label, such as: ext4 "Home".
    public var description: String {
        Filesystem.displayName(guestType: fsType) + (label.map { " \"\($0)\"" } ?? "")
    }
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
            return "\(path) is in use. Close anything open on it and try again."
        case .chooseVolume(let volumes):
            return "This disk holds more than one volume:\n"
                + volumes.map { "  \($0.name)  \($0.description)" }.joined(separator: "\n")
        }
    }
}

func systemError(_ action: String, _ code: Int32 = errno) -> AnyMountError {
    .message("\(action): \(String(cString: strerror(code)))")
}
