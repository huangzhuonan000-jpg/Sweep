// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Sweep",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "Sweep", targets: ["MacCleaner"])],
    targets: [
        .target(name: "DiskWalk"),
        .executableTarget(name: "MacCleaner", dependencies: ["DiskWalk"]),
        .testTarget(name: "MacCleanerTests", dependencies: ["MacCleaner"], resources: [.copy("Fixtures")])
    ]
)
