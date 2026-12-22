// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AnyMount",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AnyMountKit", targets: ["AnyMountKit"]),
        .executable(name: "anymount", targets: ["anymount"]),
        .executable(name: "AnyMountApp", targets: ["AnyMountApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0")
    ],
    targets: [
        .target(name: "AnyMountKit"),
        .executableTarget(
            name: "anymount",
            dependencies: [
                "AnyMountKit",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(name: "AnyMountApp", dependencies: ["AnyMountKit"]),
        .testTarget(name: "AnyMountKitTests", dependencies: ["AnyMountKit"]),
    ],
    swiftLanguageModes: [.v5]
)
