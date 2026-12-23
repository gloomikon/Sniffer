// swift-tools-version: 6.0
import PackageDescription

// The link between Sniffer on an iPhone and Sniffer on the owner's Mac: pairing code, messages, encrypted connection.
// Only system frameworks.
let package = Package(
    name: "SnifferLink",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "SnifferLink", targets: ["SnifferLink"])],
    dependencies: [.package(path: "../SnifferRules")],
    targets: [
        .target(name: "SnifferLink", dependencies: ["SnifferRules"], linkerSettings: [.linkedFramework("Network")]),
        .testTarget(name: "SnifferLinkTests", dependencies: ["SnifferLink"]),
    ]
)
