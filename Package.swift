// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DNGLinearEngine",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "DNGLinearEngine", type: .dynamic, targets: ["DNGLinearEngine"])
    ],
    targets: [
        .target(name: "CRawNine", publicHeadersPath: "include",
                linkerSettings: [.linkedFramework("CoreImage"), .linkedFramework("CoreGraphics")]),
        .target(name: "DNGLinearEngine", dependencies: ["CRawNine"],
                resources: [.copy("Shaders"), .process("Library.metal")],
                linkerSettings: [.linkedFramework("Metal"), .linkedFramework("CoreVideo"),
                                 .linkedFramework("ImageIO")]),
        .testTarget(name: "DNGLinearEngineTests", dependencies: ["DNGLinearEngine"])
    ]
)
