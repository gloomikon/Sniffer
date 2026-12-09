import SwiftUI

extension WindowID {
    static let onboarding = "onboarding"
    static let simulatorCertificates = "simulator-certificates"
    static let androidCertificates = "android-certificates"
    static let sslProxyingList = "ssl-proxying-list"
}

/// "Welcome to Sniffer": the first-launch checklist. One button installs the helper, turns on the system proxy
/// and installs the certificate on every booted simulator. Each OS change happens only on a click and is undone
/// by turning the proxy off, quitting, or removing the certificate from the Certificate menu.
struct OnboardingView: View {
    let model: AppModel
    @Environment(AppRouter.self) private var router
    @Environment(\.dismissWindow) private var dismissWindow

    @State private var running = false
    @State private var failedStep: Step?
    @State private var failure: String?
    @State private var finished = false
    /// Shown next to the button so the launch-time override is the owner's visible choice, not a side effect.
    @State private var overrideAtLaunch = true

    enum Step: Hashable {
        case proxy, simulators, mac
    }

    private var proxy: SystemProxyController { model.systemProxy }
    private var certificates: CertificateController { model.certificates }

    private var bootedSimulators: [SimulatorTrust.Device] {
        certificates.simulators.filter(\.isBooted)
    }

    private var simulatorsDone: Bool {
        !bootedSimulators.isEmpty && bootedSimulators.allSatisfy { certificates.installedSimulators.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 28)
                .padding(.top, 28)
                .padding(.bottom, 20)

            VStack(spacing: 0) {
                proxyRow
                Divider().padding(.leading, 52)
                simulatorRow
                Divider().padding(.leading, 52)
                macRow
            }
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
            .padding(.horizontal, 28)

            if HelperInstaller.canInstall {
                Toggle(isOn: $overrideAtLaunch) {
                    Text("Override macOS Proxy every time Sniffer starts")
                    Text("Change it later in Settings → General.")
                }
                .toggleStyle(.checkbox)
                .disabled(running)
                .padding(.horizontal, 28)
                .padding(.top, 14)
            }
            if !HelperInstaller.canInstall, bootedSimulators.isEmpty {
                Text("Boot a simulator, then click Refresh.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 28)
                    .padding(.top, 14)
            }

            KeychainWaitNote(certificates: certificates)
                .padding(.horizontal, 28)
                .padding(.top, 10)

            Spacer(minLength: 16)
            footer
                .padding(.horizontal, 28)
                .padding(.bottom, 22)
        }
        .frame(width: 560)
        .frame(minHeight: 440)
        .task {
            overrideAtLaunch = model.settings.autoOverrideSystemProxy || !router.onboardingSeen
            await proxy.refresh()
            await certificates.refresh()
        }
        // Closing the window counts as "Not Now": it won't reopen at every launch.
        .onDisappear { router.onboardingSeen = true }
    }

    // MARK: - Header and footer

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Sniffer")
                    .font(.title.weight(.semibold))
                Text("Capture HTTP and HTTPS traffic from the iOS Simulator and Mac apps. One click sets everything up; you can undo each step later.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("Your previous proxy settings come back when you quit Sniffer.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if finished {
                Button("Done") { close() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
            } else {
                Button("Not Now") { close() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
                    .disabled(running)
                Button {
                    Task { await installAndStart() }
                } label: {
                    if running {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Installing…")
                        }
                    } else {
                        Text(failure != nil ? "Try Again" : HelperInstaller.canInstall ? "Install & Start" : "Install Certificates")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(running || (!HelperInstaller.canInstall && bootedSimulators.isEmpty))
            }
        }
    }

    // MARK: - Rows

    private var proxyRow: some View {
        ChecklistRow(
            state: proxyRowState,
            title: "Override macOS Proxy",
            detail: proxyDetail,
            error: failedStep == .proxy ? failure : nil
        ) {
            if !HelperInstaller.canInstall, proxy.state == .needsInstall || isHelperFailure {
                Button("Copy Command") { Pasteboard.copy("make install") }
                    .help("Copies \"make install\". Run it in the Sniffer folder, then open /Applications/Sniffer.app.")
                    .accessibilityHint("Copies make install to the clipboard")
            }
        }
    }

    private var proxyRowState: ChecklistState {
        switch proxy.state {
        case .on: .done
        case .checking, .working: running ? .working : .pending
        case .failed: failedStep == .proxy ? .failed : .pending
        default:
            if failedStep == .proxy { .failed }
            else if !HelperInstaller.canInstall, proxy.state == .needsInstall { .blocked }
            else { .pending }
        }
    }

    private var isHelperFailure: Bool {
        if case .failed = proxy.state { return true }
        return false
    }

    private var proxyDetail: String {
        if !HelperInstaller.canInstall, proxy.state == .needsInstall {
            return "This is a Debug build: the helper can only be installed by a Release build. Run make install, then open /Applications/Sniffer.app. You can still point clients at 127.0.0.1:\(model.capture.port.map(String.init) ?? "—") by hand."
        }
        return switch proxy.state {
        case .on(let port): "Mac and Simulator traffic goes through Sniffer on port \(String(port))."
        case .off: "Helper installed. Turns on the Mac's system proxy for Sniffer."
        case .needsInstall: "Installs a small helper (macOS asks for your administrator password once), then routes Mac and Simulator traffic through Sniffer."
        case .checking: "Checking the helper…"
        case .working: "Working…"
        case .failed(let message): message
        }
    }

    private var simulatorRow: some View {
        ChecklistRow(
            state: simulatorRowState,
            title: "Install the certificate on booted simulators",
            detail: simulatorDetail,
            error: failedStep == .simulators ? failure : nil
        ) {
            Button("Refresh") { Task { await certificates.refresh() } }
                .buttonStyle(.link)
                .disabled(running)
        }
    }

    private var simulatorRowState: ChecklistState {
        if failedStep == .simulators { return .failed }
        if bootedSimulators.contains(where: { certificates.busy.contains($0.id) }) { return .working }
        if simulatorsDone { return .done }
        return .pending
    }

    private var simulatorDetail: String {
        let booted = bootedSimulators
        if booted.isEmpty {
            return "No simulator is running. Boot one in Xcode or the Simulator app, then click Refresh. Later: Certificate → Install Certificate on iOS."
        }
        let names = booted.map(\.name).joined(separator: ", ")
        if simulatorsDone { return "Installed on \(names)." }
        return "Lets Sniffer read HTTPS from apps in \(names). Nothing changes on your Mac."
    }

    private var macRow: some View {
        ChecklistRow(
            state: certificates.busy.contains("mac") ? .working : certificates.trustedOnMac ? .done : failedStep == .mac ? .failed : .optional,
            title: "Trust the certificate on this Mac",
            detail: certificates.trustedOnMac
                ? "Mac apps (Safari, curl, Catalyst) accept Sniffer's certificate."
                : "Optional, only for Mac apps. macOS asks for your password.",
            error: failedStep == .mac ? failure : nil
        ) {
            if !certificates.trustedOnMac {
                VStack(alignment: .trailing, spacing: 3) {
                    Button("Trust on this Mac…") { Task { await trustOnMac() } }
                        .disabled(trustUnavailableReason != nil)
                        .accessibilityHint(trustUnavailableReason ?? "macOS asks for your password")
                    if let reason = trustUnavailableReason {
                        Text(reason)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 150, alignment: .trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    /// Why "Trust on this Mac…" can't be clicked right now; `nil` when it can.
    private var trustUnavailableReason: String? {
        if certificates.busy.contains("mac") { return "Waiting for macOS…" }
        if running { return "Wait for setup to finish." }
        switch certificates.status {
        case .loading: return "The certificate is still loading."
        case .failed: return "The certificate couldn't be loaded."
        case .ready: return nil
        }
    }

    // MARK: - Actions

    private func close() {
        router.onboardingSeen = true
        dismissWindow(id: WindowID.onboarding)
    }

    /// Helper → system proxy → simulators, stopping at the first failure so "Try Again" resumes there.
    private func installAndStart() async {
        running = true
        failedStep = nil
        failure = nil
        defer { running = false }

        // 1. Helper and system proxy.
        if HelperInstaller.canInstall {
            await proxy.refresh()
            // Only a missing helper is (re)installed: a failed enable must not trigger another admin prompt.
            if proxy.state == .needsInstall {
                await proxy.install()
                if case .failed(let message) = proxy.state { return fail(.proxy, message) }
                if proxy.state == .needsInstall { return fail(.proxy, "The helper didn't start. Try again.") }
            }
            if !proxy.isOn {
                guard let port = model.capture.port else {
                    let reason = if case .failed(let message) = model.capture.status { message } else { "Sniffer isn't listening." }
                    return fail(.proxy, reason + " Change the port in Settings → General.")
                }
                await proxy.enable(port: port)
                if case .failed(let message) = proxy.state { return fail(.proxy, message) }
            }
            model.settings.autoOverrideSystemProxy = overrideAtLaunch
        }

        // 2. Certificate on booted simulators.
        for _ in 0..<40 where certificates.status == .loading {
            try? await Task.sleep(for: .milliseconds(250))
        }
        if case .failed(let message) = certificates.status { return fail(.simulators, message) }
        guard certificates.status == .ready else {
            return fail(.simulators, "The certificate is still loading. If macOS shows a Keychain prompt, click Always Allow, then try again.")
        }
        await certificates.refresh()
        certificates.lastError = nil
        await certificates.installOnAllBooted()
        if let error = certificates.lastError { return fail(.simulators, error) }

        router.onboardingSeen = true
        // Done once every step this build can run is done (a Debug build can't install the helper).
        finished = proxy.isOn || !HelperInstaller.canInstall
    }

    private func trustOnMac() async {
        failedStep = nil
        failure = nil
        certificates.lastError = nil
        await certificates.trustOnMac()
        if let error = certificates.lastError { fail(.mac, error) }
    }

    private func fail(_ step: Step, _ message: String) {
        failedStep = step
        failure = message
    }
}

/// One checklist line: a status tick, title, explanation, optional trailing control and an inline error.
private enum ChecklistState {
    case pending, working, done, failed, blocked, optional
}

private struct ChecklistRow<Trailing: View>: View {
    let state: ChecklistState
    let title: String
    let detail: String
    let error: String?
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            tick
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            trailing
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title), \(accessibilityState)")
    }

    @ViewBuilder
    private var tick: some View {
        switch state {
        case .working:
            ProgressView().controlSize(.small)
        case .done:
            Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(.green)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill").font(.title3).foregroundStyle(.red)
        case .blocked:
            Image(systemName: "minus.circle.fill").font(.title3).foregroundStyle(.orange)
        case .pending:
            Image(systemName: "circle").font(.title3).foregroundStyle(.tertiary)
        case .optional:
            Image(systemName: "circle.dashed").font(.title3).foregroundStyle(.tertiary)
        }
    }

    private var accessibilityState: String {
        switch state {
        case .pending: "not done"
        case .working: "in progress"
        case .done: "done"
        case .failed: "failed"
        case .blocked: "unavailable in this build"
        case .optional: "optional"
        }
    }
}
