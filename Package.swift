// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "cloudkit-cache-swift",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "CloudKitCache", targets: ["CloudKitCache"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CloudKitCache", dependencies: ["CSQLite"]),
        .testTarget(name: "CloudKitCacheTests", dependencies: ["CloudKitCache", "CSQLite"])
    ]
)
