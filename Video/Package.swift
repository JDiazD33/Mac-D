// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MacDVideo",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "MacDVideo", targets: ["MacDVideo"])],
    targets: [
        .target(name: "MacDVideo"),
        .testTarget(name: "MacDVideoTests", dependencies: ["MacDVideo"])
    ]
)
