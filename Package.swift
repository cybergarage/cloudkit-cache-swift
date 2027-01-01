// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CloudKitStash",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "CloudKitStash", targets: ["CloudKitStash"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CloudKitStash", dependencies: ["CSQLite"]),
        .testTarget(name: "CloudKitStashTests", dependencies: ["CloudKitStash", "CSQLite"])
    ]
)
