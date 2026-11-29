// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "VideoArchiveCompressor",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "VideoArchiveCompressor",
            targets: ["VideoArchiveCompressor"]
        )
    ],
    targets: [
        .executableTarget(
            name: "VideoArchiveCompressor"
        ),
        .testTarget(
            name: "VideoArchiveCompressorTests",
            dependencies: ["VideoArchiveCompressor"]
        )
    ],
    swiftLanguageVersions: [.v5]
)
