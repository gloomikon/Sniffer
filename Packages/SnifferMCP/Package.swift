// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SnifferMCP",
    platforms: [.macOS("26.0")],
    products: [
        // Shared by the app (ControlServer, DTOs, SecretMasker) and the MCP binary (ControlClient).
        .library(name: "SnifferControl", targets: ["SnifferControl"]),
        // The stdio MCP server that ships inside Sniffer.app/Contents/MacOS.
        .executable(name: "sniffer-mcp", targets: ["sniffer-mcp"]),
    ],
    targets: [
        .target(name: "SnifferControl"),
        // The MCP protocol loop and tool table, kept out of `main` so tests can drive it in memory.
        .target(name: "SnifferMCPServer", dependencies: ["SnifferControl"]),
        .executableTarget(name: "sniffer-mcp", dependencies: ["SnifferMCPServer", "SnifferControl"]),
        .testTarget(name: "SnifferMCPTests", dependencies: ["SnifferControl", "SnifferMCPServer"]),
    ]
)
