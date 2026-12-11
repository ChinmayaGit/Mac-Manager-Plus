// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacManagerPlus",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "MacManagerPlus", targets: ["MacManagerPlus"])
    ],
    targets: [
        .executableTarget(
            name: "MacManagerPlus",
            path: "Sources/MacManagerPlus"
        )
    ]
)
