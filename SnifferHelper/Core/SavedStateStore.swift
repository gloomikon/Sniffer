import Foundation

nonisolated protocol SavedStateStore: AnyObject {
    func load() throws -> SavedProxyState?
    func save(_ state: SavedProxyState) throws
    func delete() throws
    /// Moves an unreadable saved file aside (`.corrupt`) so it can never block restore or enable again.
    func quarantine() throws
}

/// Saved settings as a binary plist. The file is written with mode 0600 and its directory with 0755;
/// in the helper both are owned by root:wheel because the helper runs as root.
nonisolated final class SavedStateFileStore: SavedStateStore {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func load() throws -> SavedProxyState? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Gone, including deleted by another helper process between checks: nothing saved, not corrupt.
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
        return try PropertyListDecoder().decode(SavedProxyState.self, from: data)
    }

    func save(_ state: SavedProxyState) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755]
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(state)
        // Write a 0600 temp file in the same directory, then rename over the target: never a readable window.
        let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        if rename(temp.path, url.path) != 0 {
            let code = errno
            try? FileManager.default.removeItem(at: temp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    func delete() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    var quarantineURL: URL { url.appendingPathExtension("corrupt") }

    func quarantine() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        guard rename(url.path, quarantineURL.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
