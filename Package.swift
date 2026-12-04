// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "monofader",
    platforms: [.macOS("14.2")],
    targets: [
        .executableTarget(name: "monofader", path: "Sources"),
        .testTarget(name: "monofaderTests", dependencies: ["monofader"], path: "Tests"),
    ]
)
