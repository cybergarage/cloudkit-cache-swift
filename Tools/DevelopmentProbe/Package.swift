// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0
import PackageDescription
let package = Package(
    name: "CloudKitStashDevelopmentProbe",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "CloudKitStashSource", path: "../..")],
    targets: [
        .target(name: "ProbeSupport", dependencies: [.product(name: "CloudKitStash", package: "CloudKitStashSource")]),
        .executableTarget(name: "CloudKitStashDevelopmentProbe", dependencies: ["ProbeSupport"]),
        .testTarget(name: "ProbeSupportTests", dependencies: ["ProbeSupport"])
    ]
)
