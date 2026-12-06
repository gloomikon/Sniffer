import Foundation
import SQLite3

/// Puts Sniffer's root certificate into iOS Simulators' trust stores and takes it out again.
///
/// Install uses `simctl keychain <udid> add-root-cert` (the device must be booted). `simctl` has no remove,
/// so removal deletes our row (keyed by the certificate's SHA-256) from the device's `TrustStore.sqlite3`
/// and restarts the device so `trustd` forgets it.
nonisolated enum SimulatorTrust {
    struct Device: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let runtime: String
        let isBooted: Bool
        let dataPath: String
    }

    enum Failure: Error, LocalizedError {
        case command(String)

        var errorDescription: String? {
            switch self {
            case .command(let message): message
            }
        }
    }

    /// Booted devices plus shut-down ones that already carry our root (so it can be removed).
    static func devices(rootSHA256: [UInt8]) throws -> [Device] {
        let output = try run(["simctl", "list", "-j", "devices"])
        guard let json = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any],
              let runtimes = json["devices"] as? [String: [[String: Any]]] else { return [] }
        var result: [Device] = []
        for (runtime, devices) in runtimes {
            for device in devices {
                guard let udid = device["udid"] as? String,
                      let name = device["name"] as? String,
                      let dataPath = device["dataPath"] as? String,
                      device["isAvailable"] as? Bool ?? true else { continue }
                let booted = (device["state"] as? String) == "Booted"
                let item = Device(
                    id: udid,
                    name: name,
                    runtime: runtimeName(runtime),
                    isBooted: booted,
                    dataPath: dataPath
                )
                if booted || isInstalled(rootSHA256: rootSHA256, on: item) {
                    result.append(item)
                }
            }
        }
        return result.sorted { ($0.isBooted ? 0 : 1, $0.name) < ($1.isBooted ? 0 : 1, $1.name) }
    }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-27-0` → `iOS 27.0`.
    static func runtimeName(_ identifier: String) -> String {
        guard let last = identifier.split(separator: ".").last else { return identifier }
        let parts = last.split(separator: "-")
        guard let platform = parts.first else { return String(last) }
        return "\(platform) " + parts.dropFirst().joined(separator: ".")
    }

    static func trustStorePaths(for device: Device) -> [String] {
        [
            device.dataPath + "/private/var/protected/trustd/private/TrustStore.sqlite3",
            device.dataPath + "/Library/Keychains/TrustStore.sqlite",
        ].filter { FileManager.default.fileExists(atPath: $0) }
    }

    static func isInstalled(rootSHA256: [UInt8], on device: Device) -> Bool {
        trustStorePaths(for: device).contains { path in
            (try? countRows(sha256: rootSHA256, path: path, delete: false)) ?? 0 > 0
        }
    }

    static func install(rootPEMFile: URL, on device: Device) throws {
        guard device.isBooted else { throw Failure.command("Boot \(device.name) first: certificates can only be added to a running simulator.") }
        _ = try run(["simctl", "keychain", device.id, "add-root-cert", rootPEMFile.path])
    }

    /// Removes our row and restarts the device if it was running.
    static func remove(rootSHA256: [UInt8], from device: Device) throws {
        for path in trustStorePaths(for: device) {
            _ = try countRows(sha256: rootSHA256, path: path, delete: true)
        }
        if device.isBooted {
            _ = try? run(["simctl", "shutdown", device.id])
            _ = try run(["simctl", "boot", device.id])
        }
    }

    // MARK: - Helpers

    private static func countRows(sha256: [UInt8], path: String, delete: Bool) throws -> Int {
        var db: OpaquePointer?
        let flags = delete ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw Failure.command("Can't open \(path)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        let sql = delete ? "DELETE FROM tsettings WHERE sha256 = ?" : "SELECT COUNT(*) FROM tsettings WHERE sha256 = ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw Failure.command(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sha256.withUnsafeBytes { bytes in
            _ = sqlite3_bind_blob(statement, 1, bytes.baseAddress, Int32(bytes.count), transient)
        }
        let step = sqlite3_step(statement)
        if delete {
            guard step == SQLITE_DONE else { throw Failure.command(String(cString: sqlite3_errmsg(db))) }
            return Int(sqlite3_changes(db))
        }
        guard step == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int(statement, 0))
    }

    /// Runs `xcrun <arguments>` and returns stdout. Blocking.
    @discardableResult
    static func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure.command(message.isEmpty ? "xcrun \(arguments.joined(separator: " ")) failed" : message)
        }
        return String(decoding: stdout, as: UTF8.self)
    }
}
