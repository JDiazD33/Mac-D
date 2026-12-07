// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MacDPointer",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "MacDPointer", targets: ["MacDPointer"])],
    targets: [
        .target(name: "MacDPointer"),
        .testTarget(name: "MacDPointerTests", dependencies: ["MacDPointer"])
    ]
)
