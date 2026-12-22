import AnyMountKit
import Foundation

// The server needs the bare main thread, which Swift's async entry point does
// not give, so it branches off before the command line is parsed.
if CommandLine.arguments.dropFirst() == [MountServer.command] {
    MountServer.main()
}
Task {
    await AnyMount.main()
    exit(0)
}
dispatchMain()
