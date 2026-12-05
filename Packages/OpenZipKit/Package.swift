// swift-tools-version: 6.2
import PackageDescription

// Everything that is not user interface: listing an archive, extracting from it, creating
// and changing one, and what has to happen around that on a Mac (quarantine, resource
// forks, where extracted files end up). The app target only adds windows on top.
//
// The reading and writing itself is done by programs the kit runs as separate processes:
// 7-Zip's console program, and for zip archives `ozip`, the helper of this package that
// creates and extracts them on every core. The tests need 7-Zip: scripts/build-7zz.sh
// builds it.
let package = Package(
    name: "OpenZipKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "OpenZipKit", targets: ["OpenZipKit"]),
        .executable(name: "ozip", targets: ["ozip"]),
    ],
    targets: [
        .target(name: "OpenZipKit"),
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .executableTarget(
            name: "ozip",
            dependencies: ["CZlib"]
        ),
        // The tests run the helper as the app does, as a program: `swift test` builds it
        // next to them.
        .testTarget(
            name: "OpenZipKitTests",
            dependencies: ["OpenZipKit"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
