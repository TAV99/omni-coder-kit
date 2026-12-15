// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "OmniKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "OmniCore", targets: ["OmniCore"]),
        .library(name: "OmniMock", targets: ["OmniMock"]),
        .library(name: "OmniUI", targets: ["OmniUI"]),
        .executable(name: "OmniNativeDev", targets: ["OmniNativeDev"]),
    ],
    targets: [
        .target(name: "OmniCore"),
        .target(name: "OmniMock", dependencies: ["OmniCore"]),
        .target(name: "OmniUI", dependencies: ["OmniCore"]),
        .executableTarget(name: "OmniNativeDev", dependencies: ["OmniUI", "OmniMock"]),
        .testTarget(name: "OmniCoreTests", dependencies: ["OmniCore"]),
        .testTarget(name: "OmniMockTests", dependencies: ["OmniMock"]),
        .testTarget(name: "OmniUITests", dependencies: ["OmniUI", "OmniMock"]),
    ],
    swiftLanguageModes: [.v6]
)
