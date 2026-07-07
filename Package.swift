// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "bzip2",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .executableTarget(
            name: "bzip2"
        ),
        .testTarget(
            name: "bzip2Tests",
            dependencies: ["bzip2"]
        ),
    ]
)
