// swift-tools-version: 6.0
import PackageDescription

// Pure rule logic for Sniffer: rule model, on-disk store, URL matching and the
// JavaScriptCore script runtime. Only system frameworks, no third-party code.
let package = Package(
    name: "SnifferRules",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .library(name: "SnifferRules", targets: ["SnifferRules"]),
    ],
    targets: [
        .target(
            name: "SnifferRules",
            linkerSettings: [
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("CoreServices", .when(platforms: [.macOS])),
            ]
        ),
        .testTarget(
            name: "SnifferRulesTests",
            dependencies: ["SnifferRules"]
        ),
    ]
)
