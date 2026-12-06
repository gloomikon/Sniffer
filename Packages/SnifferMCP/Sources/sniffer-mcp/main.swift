import Foundation
import SnifferControl
import SnifferMCPServer

// sniffer-mcp: MCP over stdio. stdout carries protocol messages only; diagnostics go to stderr.
// Talks to the running Sniffer app over its control socket and has no other side effects.

signal(SIGPIPE, SIG_IGN)

let outputLock = NSLock()

@Sendable func writeLine(_ line: String) {
    outputLock.withLock {
        try? FileHandle.standardOutput.write(contentsOf: Data((line + "\n").utf8))
    }
}

@Sendable func logLine(_ message: String) {
    try? FileHandle.standardError.write(contentsOf: Data("sniffer-mcp: \(message)\n".utf8))
}

let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
let socketPath = ProcessInfo.processInfo.environment["SNIFFER_CONTROL_SOCKET"]
    ?? ControlPaths.socketPathForEnclosingApp(executable: executable)
let server = MCPServer(client: ControlClient(socketPath: socketPath), log: logLine)

do {
    try await server.run(lines: MCPServer.lines(fromFileDescriptor: STDIN_FILENO), write: writeLine)
} catch {
    logLine("stdin failed: \(error)")
    exit(1)
}
