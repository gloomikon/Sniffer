import Darwin
import Foundation
import Synchronization

/// Reads Map Local body files safely and caches them.
///
/// - The file is opened with `O_NOFOLLOW` (a symlink as the last component is refused) and
///   `O_NONBLOCK` (a FIFO cannot hang the proxy); it must be a regular file.
/// - The real path of the opened file must stay inside the folder's real directory, so a
///   symlinked parent directory swapped in after loading cannot leak other files.
/// - Files over `maxSize` are refused.
/// - Contents are cached by real path, inode, size and modification time.
final class BodyFileReader: Sendable {
    static let maxSize = 50 * 1024 * 1024
    /// Total cached bytes; the cache is emptied when a new entry would exceed it.
    static let defaultCacheBytes = 100 * 1024 * 1024
    private let maxCacheBytes: Int

    enum Failure: Error, Equatable {
        case missing
        case symlink
        case notRegularFile
        case outsideFolder
        case tooLarge(Int64)
        case io(String)

        func message(file: String) -> String {
            switch self {
            case .missing: "Body file missing: \(file)"
            case .symlink: "Body file is a symbolic link, which is not allowed: \(file)"
            case .notRegularFile: "Body file is not a regular file: \(file)"
            case .outsideFolder: "Body file resolves outside its folder: \(file)"
            case .tooLarge(let size): "Body file is larger than \(BodyFileReader.maxSize / 1024 / 1024) MB (\(size) bytes): \(file)"
            case .io(let message): "Body file could not be read (\(message)): \(file)"
            }
        }
    }

    private struct Key: Hashable {
        var path: String
        var device: Int32
        var inode: UInt64
        var size: Int64
        var mtimeSec: Int
        var mtimeNsec: Int
    }

    private struct Cache {
        var entries: [String: (key: Key, data: Data)] = [:]
        var bytes = 0
    }

    private let cache = Mutex(Cache())

    init(maxCacheBytes: Int = defaultCacheBytes) { self.maxCacheBytes = maxCacheBytes }

    func read(_ url: URL, inside dir: URL) -> Result<Data, Failure> {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP { return .failure(.symlink) }
            if code == ENOENT || code == ENOTDIR { return .failure(.missing) }
            return .failure(.io(String(cString: strerror(code))))
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failure(.io(String(cString: strerror(errno)))) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
        guard info.st_size <= Int64(Self.maxSize) else { return .failure(.tooLarge(info.st_size)) }

        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return .failure(.io(String(cString: strerror(errno)))) }
        let realFile = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        guard let realDirC = realpath(dir.path, nil) else { return .failure(.outsideFolder) }
        let realDir = String(cString: realDirC)
        free(realDirC)
        guard realFile.hasPrefix(realDir.hasSuffix("/") ? realDir : realDir + "/") else { return .failure(.outsideFolder) }

        let key = Key(
            path: realFile,
            device: info.st_dev,
            inode: info.st_ino,
            size: info.st_size,
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )
        if let hit = cache.withLock({ $0.entries[realFile] }), hit.key == key {
            return .success(hit.data)
        }

        // Read up to one byte past the limit so a file that grew since fstat is still refused.
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.io(String(cString: strerror(errno))))
            }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
            if data.count > Self.maxSize { return .failure(.tooLarge(Int64(data.count))) }
        }

        cache.withLock { cache in
            if let old = cache.entries[realFile] { cache.bytes -= old.data.count }
            guard data.count <= maxCacheBytes else { return }
            if cache.bytes + data.count > maxCacheBytes {
                cache.entries.removeAll()
                cache.bytes = 0
            }
            cache.entries[realFile] = (key, data)
            cache.bytes += data.count
        }
        return .success(data)
    }
}
