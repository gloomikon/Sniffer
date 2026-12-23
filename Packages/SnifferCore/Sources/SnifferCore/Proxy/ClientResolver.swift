#if os(macOS)
import Darwin
import Foundation
import Synchronization

/// Finds which process opened a proxied connection: the process holding a TCP socket whose local port is
/// the connection's source port and whose remote port is the proxy's. Simulator apps are plain Mac
/// processes under `CoreSimulator/Devices/<udid>/`, so they resolve the same way.
final class ClientResolver: Sendable {
    private let queue = DispatchQueue(label: "sniffer.client-resolver", qos: .utility)
    /// Processes that opened recent connections: checked first, as apps reuse the proxy a lot.
    private let recentPIDs = Mutex<[pid_t]>([])
    private let deviceNames = Mutex<[String: String]>([:])
    private let clientsByPath = Mutex<[String: Client]>([:])

    /// Resolves on a background queue; `completion` runs there too.
    func resolve(sourcePort: Int, proxyPort: Int, completion: @escaping @Sendable (Client?) -> Void) {
        queue.async { [self] in
            completion(resolveNow(sourcePort: sourcePort, proxyPort: proxyPort))
        }
    }

    func resolveNow(sourcePort: Int, proxyPort: Int) -> Client? {
        let recent = recentPIDs.withLock { $0 }
        let pid = recent.first { Self.owns(pid: $0, sourcePort: sourcePort, proxyPort: proxyPort) }
            ?? Self.allPIDs().first { !recent.contains($0) && Self.owns(pid: $0, sourcePort: sourcePort, proxyPort: proxyPort) }
        guard let pid else { return nil }
        recentPIDs.withLock { list in
            list.removeAll { $0 == pid }
            list.insert(pid, at: 0)
            if list.count > 16 { list.removeLast() }
        }
        return client(for: pid)
    }

    private func client(for pid: pid_t) -> Client? {
        guard let path = Self.executablePath(pid) else { return nil }
        if var cached = clientsByPath.withLock({ $0[path] }) {
            cached.pid = pid
            return cached
        }
        let bundle = Self.enclosingAppBundle(of: path)
        let name = bundle.flatMap { Self.displayName(of: $0) } ?? (path as NSString).lastPathComponent
        let client = Client(
            pid: pid,
            name: name,
            device: simulatorDevice(for: path),
            bundleIdentifier: bundle?.bundleIdentifier,
            executablePath: path
        )
        clientsByPath.withLock { $0[path] = client }
        return client
    }

    // MARK: Simulator

    /// `…/CoreSimulator/Devices/<UDID>/…` → the device's name from its `device.plist`.
    private func simulatorDevice(for path: String) -> String? {
        guard let range = path.range(of: "/CoreSimulator/Devices/") else { return nil }
        let rest = path[range.upperBound...]
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let udid = String(rest[..<slash])
        if let name = deviceNames.withLock({ $0[udid] }) { return name }
        let devicesDir = String(path[..<range.upperBound])
        let plist = devicesDir + udid + "/device.plist"
        let name = (NSDictionary(contentsOfFile: plist)?["name"] as? String) ?? "Simulator"
        deviceNames.withLock { $0[udid] = name }
        return name
    }

    // MARK: libproc

    private static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let filled = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return [] }
        // Newest processes last in the list; apps making requests are usually recent.
        return Array(pids.prefix(Int(filled)).filter { $0 > 0 }.reversed())
    }

    private static func owns(pid: pid_t, sourcePort: Int, proxyPort: Int) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return false }
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
            guard got == Int32(MemoryLayout<socket_fdinfo>.size),
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp.tcpsi_ini
            let local = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_lport)))
            let remote = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.insi_fport)))
            if local == sourcePort, remote == proxyPort { return true }
        }
        return false
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func enclosingAppBundle(of path: String) -> Bundle? {
        var url = URL(fileURLWithPath: path)
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" { return Bundle(url: url) }
        }
        return nil
    }

    private static func displayName(of bundle: Bundle) -> String? {
        (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? bundle.bundleURL.deletingPathExtension().lastPathComponent
    }
}
#else
/// iOS has no API for finding the process behind a socket: clients stay unknown.
final class ClientResolver: Sendable {
    func resolve(sourcePort: Int, proxyPort: Int, completion: @escaping @Sendable (Client?) -> Void) {
        completion(nil)
    }
}
#endif
