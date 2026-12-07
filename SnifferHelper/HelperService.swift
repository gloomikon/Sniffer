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
    /// Returns false when saved settings exist but could not be put back.
    @discardableResult
    func recoverAtLaunch() -> Bool {
        queue.sync {
            do {
                if try controller.restore() { log.notice("Restored proxy settings left over from a previous run") }
                return true
            } catch {
                log.error("Recovery restore failed: \(error.localizedDescription, privacy: .public)")
                return false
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

    func status() -> (enabled: Bool, port: Int, autoProxy: Bool) {
        queue.sync {
            let autoProxy = (try? controller.autoProxyEnabled()) ?? false
            guard let port = try? controller.enabledPort() else { return (false, 0, autoProxy) }
            return (true, port, autoProxy)
        }
    }

    func connectionDropped(_ connection: ObjectIdentifier) {
        queue.sync {
            guard owner == connection else { return }
            _ = restoreLocked(reason: "app connection dropped")
        }
    }

    /// Restores settings, then deletes the helper's files. If the restore fails, nothing is deleted: the saved
    /// settings file and the boot-time recovery are the only way back, so the helper stays to try again.
    /// The caller unloads the job afterwards. Returns (files removed, message for the app).
    func uninstall() -> (removed: Bool, message: String?) {
        queue.sync {
            if let restoreError = restoreLocked(reason: "uninstall") {
                return (false, "The helper was not removed: the previous proxy settings could not be restored "
                    + "(\(restoreError)). It stays installed so it can restore them later.")
            }
            let paths = [
                HelperConstants.allowedCallersPath,
                HelperConstants.savedProxiesPath,
                HelperConstants.savedProxiesPath + ".corrupt",
                HelperConstants.launchDaemonPlistPath,
                HelperConstants.installedBinaryPath,
            ]
            var removeError: String?
            for path in paths where FileManager.default.fileExists(atPath: path) {
                do { try FileManager.default.removeItem(atPath: path) } catch { removeError = error.localizedDescription }
            }
            // Remove the support directory only if nothing else lives there.
            if (try? FileManager.default.contentsOfDirectory(atPath: HelperConstants.supportDirectoryPath))?.isEmpty == true {
                try? FileManager.default.removeItem(atPath: HelperConstants.supportDirectoryPath)
            }
            if let removeError { return (false, "Cannot remove the helper: \(removeError)") }
            return (true, nil)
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

    func status(reply: @escaping @Sendable (Bool, Int, Bool) -> Void) {
        let status = core.status()
        reply(status.enabled, status.port, status.autoProxy)
    }

    func uninstall(reply: @escaping @Sendable (String?) -> Void) {
        let result = core.uninstall()
        reply(result.message)
        guard result.removed else { return }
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
        guard let requirement = CallerVerifier.combinedRequirement(CallerVerifier.allowedRequirements()) else {
            log.error("No valid allow-list; rejecting pid \(connection.processIdentifier, privacy: .public)")
            return false
        }
        // Primary check, before resume(): XPC enforces the pinned requirement on every message by audit token.
        connection.setCodeSigningRequirement(requirement)
        guard CallerVerifier.isAcceptable(connection, requirement: requirement) else {
            log.error("Rejected connection from pid \(connection.processIdentifier, privacy: .public)")
            return false
        }

        let connectionID = ObjectIdentifier(connection)
        connection.exportedInterface = NSXPCInterface(with: SnifferHelperProtocol.self)
        connection.exportedObject = HelperSession(
            core: core, callerPID: connection.processIdentifier, connectionID: connectionID
        )
        let core = core
        connection.invalidationHandler = { @Sendable in core.connectionDropped(connectionID) }
        connection.interruptionHandler = { @Sendable in core.connectionDropped(connectionID) }
        connection.resume()
        return true
    }
}
