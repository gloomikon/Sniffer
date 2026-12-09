import Foundation

/// Android emulators and USB devices, through the Android SDK's `adb`.
///
/// Since Android 11 only the person holding the device can add a CA certificate, so Sniffer copies the file
/// over and opens the right Settings screen. It can't tell whether the certificate was installed.
nonisolated enum AndroidDevices {
    struct Device: Identifiable, Hashable, Sendable {
        enum State: Hashable, Sendable { case ready, unauthorized, offline }

        /// The adb serial ("emulator-5554").
        let id: String
        var name: String
        let state: State

        var isEmulator: Bool { id.hasPrefix("emulator-") }
    }

    enum Failure: Error, LocalizedError {
        case adbMissing
        case command(String)

        var errorDescription: String? {
            switch self {
            case .adbMissing: "adb wasn't found."
            case .command(let message): message
            }
        }
    }

    static var certificateName: String {
        #if DEBUG
        "Sniffer Debug Root CA.crt"
        #else
        "Sniffer Root CA.crt"
        #endif
    }

    static func devices() throws -> [Device] {
        let adb = try adbPath()
        return parse(try run(adb, ["devices", "-l"])).map { device in
            guard device.isEmulator, device.state == .ready,
                  let output = try? run(adb, ["-s", device.id, "emu", "avd", "name"], timeout: 3),
                  let name = output.split(whereSeparator: \.isNewline).first.map(String.init), name != "OK" else { return device }
            var named = device
            named.name = name
            return named
        }
    }

    /// Copies the certificate (public part) to the device's Download folder and opens its security settings.
    static func sendCertificate(_ pemFile: URL, to device: Device) throws {
        let adb = try adbPath()
        try run(adb, ["-s", device.id, "push", pemFile.path, "/sdcard/Download/" + certificateName], timeout: 30)
        // "More security & privacy" (Android 13+) holds "Encryption & credentials"; older versions have it
        // in the security settings. Opening Settings is a convenience: the steps work without it.
        for action in ["com.android.settings.MORE_SECURITY_PRIVACY_SETTINGS", "android.settings.SECURITY_SETTINGS"] {
            if let output = try? run(adb, ["-s", device.id, "shell", "am", "start", "-a", action]),
               !output.contains("Error:") { break }
        }
    }

    /// The output of `adb devices -l`.
    static func parse(_ output: String) -> [Device] {
        // adb may print notices before the list.
        let lines = output.split(whereSeparator: \.isNewline)
        guard let header = lines.firstIndex(where: { $0.hasPrefix("List of devices") }) else { return [] }
        return lines[(header + 1)...].compactMap { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard words.count >= 2, !line.hasPrefix("*") else { return nil }
            let state: Device.State = switch words[1] {
            case "device": .ready
            case "unauthorized": .unauthorized
            default: .offline
            }
            let model = words.first { $0.hasPrefix("model:") }?.dropFirst("model:".count)
            return Device(id: words[0], name: model.map { $0.replacingOccurrences(of: "_", with: " ") } ?? words[0], state: state)
        }
    }

    // MARK: - adb

    private static func adbPath() throws -> String {
        var candidates: [String] = []
        let environment = ProcessInfo.processInfo.environment
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let sdk = environment[key] { candidates.append(sdk + "/platform-tools/adb") }
        }
        candidates += [
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb",
            "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
        ]
        guard let found = candidates.first(where: FileManager.default.isExecutableFile) else { throw Failure.adbMissing }
        return found
    }

    /// Blocking. Output goes to a file, not a pipe: an adb server started by this call could keep a pipe open forever.
    @discardableResult
    private static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval = 10) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sniffer-adb-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: file) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            throw Failure.command("The device didn't answer in time. Reconnect it and try again.")
        }
        let output = String(decoding: try Data(contentsOf: file), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw Failure.command(output.isEmpty ? "\((tool as NSString).lastPathComponent) failed" : output)
        }
        return output
    }
}
