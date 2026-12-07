// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MacDPairing",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "MacDPairing", targets: ["MacDPairing"])],
    targets: [
        .target(name: "MacDPairing"),
        .testTarget(name: "MacDPairingTests", dependencies: ["MacDPairing"])
    ]
)
