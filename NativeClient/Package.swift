// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "ChatCinemaNativeCore",
    platforms: [.macOS(.v13), .tvOS(.v17)],
    products: [.library(name: "NativeCore", targets: ["NativeCore"])],
    targets: [
        .target(name: "NativeCore", path: ".", sources: ["TelegramSession.swift", "NativeVideoCatalog.swift", "NativeMediaPresentation.swift", "NativeRangeReader.swift", "NativeThumbnailLoader.swift", "NativeCacheMaintenance.swift", "NativeHiddenVideos.swift", "NativeHTTPRange.swift", "NativeMediaSource.swift", "InfuseLink.swift", "WorldPulseCore.swift"]),
        .testTarget(name: "NativeCoreTests", dependencies: ["NativeCore"], path: "Tests/Core")
    ]
)
