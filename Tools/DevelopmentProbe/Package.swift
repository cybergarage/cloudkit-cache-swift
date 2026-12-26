// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0
import PackageDescription
let package = Package(
    name: "CloudKitCacheDevelopmentProbe",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "CloudKitCacheSource", path: "../..")],
    targets: [
        .target(name: "ProbeSupport", dependencies: [.product(name: "CloudKitCache", package: "CloudKitCacheSource")]),
        .executableTarget(name: "CloudKitCacheDevelopmentProbe", dependencies: ["ProbeSupport"]),
        .testTarget(name: "ProbeSupportTests", dependencies: ["ProbeSupport"])
    ]
)
