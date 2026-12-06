import Foundation
import os

/// Shared helper state. Everything that touches proxy settings runs on `queue`, one call at a time.
final class HelperCore: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.gloomikon.sniffer.helper.core")
    let controller: ProxyController
    private let log = Logger(subsystem: HelperConstants.label, category: "core")
    /// The connection that enabled the proxy. When it drops (app quit or crash), settings are restored.
    private var owner: ObjectIdentifier?

    init(controller: ProxyController) {
        self.controller = controller
    }

    /// Crash / reboot recovery: a saved file at start means the previous run never restored.
    func recoverAtLaunch() {
        queue.sync {
            do {
                if try controller.restore() { log.notice("Restored proxy settings left over from a previous run") }
            } catch {
                log.error("Recovery restore failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func enable(port: Int, callerPID: pid_t, connection: ObjectIdentifier) -> String? {
        queue.sync {
            guard PortValidation.isValid(port) else { return ProxyControllerError.invalidPort(port).localizedDescription }
            guard ListenerCheck.process(callerPID, listensOnLoopbackPort: port) else {
                return "Sniffer is not listening on 127.0.0.1:\(port)."
            }
            do {
                try controller.enable(port: port)
                owner = connection
                log.notice("Proxy enabled on port \(port, privacy: .public)")
                return nil
            } catch {
                log.error("Enable failed: \(error.localizedDescription, privacy: .public)")
                // Never leave a half-applied state behind.
                _ = try? controller.restore()
                owner = nil
                return error.localizedDescription
            }
        }
    }

    func disable() -> String? {
        queue.sync { restoreLocked(reason: "disable") }
    }

    func status() -> (Bool, Int) {
        queue.sync {
            guard let port = try? controller.enabledPort() else { return (false, 0) }
            return (true, port)
        }
    }

    func connectionDropped(_ connection: ObjectIdentifier) {
        queue.sync {
            guard owner == connection else { return }
            _ = restoreLocked(reason: "app connection dropped")
        }
    }

    /// Restores settings, deletes the helper's files. The caller unloads the job afterwards.
    func uninstall() -> String? {
        queue.sync {
            if let error = restoreLocked(reason: "uninstall") { return error }
            let paths = [
                HelperConstants.allowedCallersPath,
                HelperConstants.savedProxiesPath,
                HelperConstants.launchDaemonPlistPath,
                HelperConstants.installedBinaryPath,
            ]
            for path in paths where FileManager.default.fileExists(atPath: path) {
                do { try FileManager.default.removeItem(atPath: path) } catch { return error.localizedDescription }
            }
            // Remove the support directory only if nothing else lives there.
            if (try? FileManager.default.contentsOfDirectory(atPath: HelperConstants.supportDirectoryPath))?.isEmpty == true {
                try? FileManager.default.removeItem(atPath: HelperConstants.supportDirectoryPath)
            }
            return nil
        }
    }

    /// Restore on SIGTERM (launchctl bootout, shutdown). Called on `queue`.
    func restoreForTermination() {
        _ = restoreLocked(reason: "termination")
    }

    private func restoreLocked(reason: String) -> String? {
        do {
            if try controller.restore() {
                log.notice("Proxy settings restored (\(reason, privacy: .public))")
            }
            owner = nil
            return nil
        } catch {
            log.error("Restore failed (\(reason, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return error.localizedDescription
        }
    }
}

/// The object exported to one verified connection.
final class HelperSession: NSObject, SnifferHelperProtocol, @unchecked Sendable {
    private let core: HelperCore
    private let callerPID: pid_t
    private let connectionID: ObjectIdentifier

    init(core: HelperCore, callerPID: pid_t, connectionID: ObjectIdentifier) {
        self.core = core
        self.callerPID = callerPID
        self.connectionID = connectionID
    }

    func version(reply: @escaping @Sendable (String) -> Void) {
        reply(HelperConstants.version)
    }

    func enableProxy(port: Int, reply: @escaping @Sendable (String?) -> Void) {
        reply(core.enable(port: port, callerPID: callerPID, connection: connectionID))
    }

    func disableProxy(reply: @escaping @Sendable (String?) -> Void) {
        reply(core.disable())
    }

    func status(reply: @escaping @Sendable (Bool, Int) -> Void) {
        let (enabled, port) = core.status()
        reply(enabled, port)
    }

    func uninstall(reply: @escaping @Sendable (String?) -> Void) {
        let error = core.uninstall()
        reply(error)
        guard error == nil else { return }
        // Give the reply time to leave, then unload ourselves (launchd sends SIGTERM; exit as a fallback).
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            let launchctl = Process()
            launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            launchctl.arguments = ["bootout", "system/\(HelperConstants.label)"]
            try? launchctl.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { exit(0) }
        }
    }
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let core: HelperCore
    private let log = Logger(subsystem: HelperConstants.label, category: "listener")

    init(core: HelperCore) {
        self.core = core
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let requirements = CallerVerifier.allowedRequirements()
        guard CallerVerifier.isAllowed(connection, requirements: requirements) else {
            log.error("Rejected connection from pid \(connection.processIdentifier, privacy: .public)")
            return false
        }
        // XPC re-checks the requirement on every message, not only at accept time.
        connection.setCodeSigningRequirement(CallerVerifier.combinedRequirement(requirements))

        let connectionID = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: SnifferHelperProtocol.self)
        connection.exportedObject = HelperSession(
            core: core, callerPID: CallerVerifier.pid(of: connection), connectionID: connectionID
        )
        let core = core
        connection.invalidationHandler = { @Sendable in core.connectionDropped(connectionID) }
        connection.interruptionHandler = { @Sendable in core.connectionDropped(connectionID) }
        connection.resume()
        return true
    }
}
