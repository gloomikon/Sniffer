import Darwin
import Foundation

/// Checks, through libproc, that a process owns a TCP socket listening on a loopback (or wildcard) address and port.
nonisolated enum ListenerCheck {
    static func process(_ pid: pid_t, listensOnLoopbackPort port: Int) -> Bool {
        guard pid > 0, PortValidation.isValid(port) else { return false }
        let fdInfoSize = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        // Room for descriptors opened between the two calls.
        let capacity = Int(needed) / fdInfoSize + 32
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let filled = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return false }
        let count = min(Int(filled) / fdInfoSize, capacity)

        for fd in fds.prefix(count) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size else { continue }
            let socket = info.psi
            guard socket.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = socket.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            let ini = tcp.tcpsi_ini
            let localPort = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport)))
            guard localPort == port else { continue }
            if isLoopbackOrAny(ini, family: socket.soi_family) { return true }
        }
        return false
    }

    private static func isLoopbackOrAny(_ ini: in_sockinfo, family: Int32) -> Bool {
        switch family {
        case AF_INET:
            let address = UInt32(bigEndian: ini.insi_laddr.ina_46.i46a_addr4.s_addr)
            return address == INADDR_LOOPBACK || address == INADDR_ANY
        case AF_INET6:
            var address = ini.insi_laddr.ina_6
            let bytes = withUnsafeBytes(of: &address) { Array($0) }
            let any = bytes.allSatisfy { $0 == 0 }
            let loopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            // IPv4-mapped 127.0.0.1 (::ffff:127.0.0.1).
            let mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127
            return any || loopback || mapped
        default:
            return false
        }
    }
}
