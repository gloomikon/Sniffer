import Foundation
import Observation

/// The Mac's system proxy as one switch. Turning it on routes simulator and Mac app traffic through Sniffer;
/// the helper restores the previous settings when it's turned off, when Sniffer quits or crashes.
@Observable
final class SystemProxyController {
    enum State: Equatable {
        case checking
        /// No helper, or one that doesn't accept this build (after a rebuild): install needs the admin password.
        case needsInstall
        case off
        case on(port: Int)
        case working
        case failed(String)
    }

    private(set) var state = State.checking
    /// A network service uses a PAC file or auto-discovery: that can route traffic around Sniffer.
    private(set) var pacEnabled = false
    private let client = HelperClient()

    init() {
        client.onConnectionDrop = { [weak self] in
            // The helper restores settings when our connection drops; reflect that.
            Task { await self?.refresh() }
        }
    }

    var isOn: Bool {
        if case .on = state { return true }
        return false
    }

    /// The value a switch flipped to while the helper applies it. The state keeps its last settled value
    /// meanwhile, so labels and rows don't change shape (no "Working…" flash) during the short call.
    private(set) var pendingOn: Bool?

    /// What a switch should show: the requested value while it is being applied.
    var showsOn: Bool { pendingOn ?? isOn }

    func refresh() async {
        if await client.needsInstall() {
            state = .needsInstall
            return
        }
        do {
            let status = try await client.status()
            pacEnabled = status.pacEnabled
            state = status.proxyEnabled ? .on(port: status.port ?? 0) : .off
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Installs or updates the helper. Shows the macOS admin password prompt once.
    func install() async {
        state = .working
        do {
            try HelperInstaller.install()
            client.invalidate()
            // launchd needs a moment to start the new job.
            for _ in 0..<20 where await client.needsInstall() {
                try? await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        await refresh()
    }

    func enable(port: Int) async {
        pendingOn = true
        defer { pendingOn = nil }
        do {
            try await client.enable(port: port)
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        await refresh()
    }

    func disable() async {
        pendingOn = false
        defer { pendingOn = nil }
        do {
            try await client.disable()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        await refresh()
    }

    /// Called on quit: restore now rather than relying on the dropped connection.
    func disableForQuit() async {
        // A switch-on still in flight at quit leaves the state `.off`: restore anyway.
        if pendingOn != nil {
            try? await client.disable()
            return
        }
        switch state {
        case .off, .needsInstall: return
        default: try? await client.disable()
        }
    }

    func uninstall() async {
        state = .working
        var failure: String?
        do {
            try await client.uninstall()
        } catch HelperClientError.helper(let message) {
            // The helper answered: it refused (restore failed, files kept) or reported a removal error.
            // The admin-password fallback would not do better, so say what happened instead.
            failure = message
        } catch {
            // Unreachable, refused this build, or timed out: remove with the admin password.
            do {
                try HelperInstaller.uninstall()
            } catch HelperInstallerError.cancelled {
                // The person closed the password prompt: nothing changed.
            } catch {
                failure = "The helper was not removed: \(error.localizedDescription)"
            }
        }
        client.invalidate()
        await refresh()
        if let failure { state = .failed(failure) }
    }
}
