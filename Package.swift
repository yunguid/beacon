// swift-tools-version:5.9
// Used for `swift test` only. The app bundle is still built by the Makefile.
import PackageDescription

let package = Package(
    name: "Beacon",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Beacon"
        ),
        .testTarget(
            name: "BeaconTests",
            dependencies: ["Beacon"],
            path: "Tests/BeaconTests"
        ),
    ]
)
