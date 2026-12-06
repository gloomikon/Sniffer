import SwiftUI

/// Certificate → Install Certificate on iOS → Simulators…: every simulator with its state and Install/Remove.
struct SimulatorCertificatesView: View {
    let certificates: CertificateController
    @State private var confirmingRemove: SimulatorTrust.Device?

    private var bootedWithout: Int {
        certificates.simulators.filter { $0.isBooted && !certificates.installedSimulators.contains($0.id) }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Install Sniffer's root certificate on iOS Simulators")
                    .font(.headline)
                Text("Simulator apps use the Mac's proxy but trust only their own certificate store. Install once per simulator; it must be running.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                KeychainWaitNote(certificates: certificates)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)

            Divider()

            if certificates.simulators.isEmpty {
                ContentUnavailableView("No simulators", systemImage: "iphone.slash",
                                       description: Text("Install a simulator runtime in Xcode, then click Refresh."))
                    .frame(maxHeight: .infinity)
            } else {
                Table(certificates.simulators) {
                    TableColumn("Simulator") { device in
                        Text(device.name)
                    }
                    TableColumn("Runtime") { device in
                        Text(device.runtime).foregroundStyle(.secondary)
                    }
                    .width(min: 70, ideal: 90, max: 140)
                    TableColumn("State") { device in
                        Text(device.isBooted ? "Booted" : "Shut Down")
                            .foregroundStyle(device.isBooted ? .primary : .secondary)
                    }
                    .width(min: 70, ideal: 80, max: 110)
                    TableColumn("Certificate") { device in
                        certificateState(device)
                    }
                    .width(min: 90, ideal: 110, max: 150)
                    TableColumn("") { device in
                        action(device)
                    }
                    .width(min: 80, ideal: 90, max: 110)
                }
            }

            if let error = certificates.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
            }

            HStack {
                Button("Refresh") { Task { await certificates.refresh() } }
                Spacer()
                Button("Install on All Booted Simulators") { Task { await certificates.installOnAllBooted() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(bootedWithout == 0 || certificates.status != .ready)
            }
            .padding(16)
        }
        .frame(minWidth: 620, minHeight: 380)
        .task { await certificates.refresh() }
        .confirmationDialog(
            "Remove the certificate from \(confirmingRemove?.name ?? "")?",
            isPresented: Binding(get: { confirmingRemove != nil }, set: { if !$0 { confirmingRemove = nil } }),
            presenting: confirmingRemove
        ) { device in
            Button("Remove", role: .destructive) { Task { await certificates.remove(from: device) } }
        } message: { device in
            Text(device.isBooted
                 ? "HTTPS from this simulator can no longer be decoded. The simulator restarts so it forgets the certificate."
                 : "HTTPS from this simulator can no longer be decoded.")
        }
    }

    @ViewBuilder
    private func certificateState(_ device: SimulatorTrust.Device) -> some View {
        if certificates.busy.contains(device.id) {
            ProgressView().controlSize(.small)
        } else if certificates.installedSimulators.contains(device.id) {
            Label("Installed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        } else {
            Text("Not installed").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func action(_ device: SimulatorTrust.Device) -> some View {
        if certificates.installedSimulators.contains(device.id) {
            Button("Remove") { confirmingRemove = device }
                .controlSize(.small)
                .disabled(certificates.busy.contains(device.id))
        } else {
            Button("Install") { Task { await certificates.install(on: device) } }
                .controlSize(.small)
                .disabled(!device.isBooted || certificates.status != .ready || certificates.busy.contains(device.id))
                .help(device.isBooted ? "Install the certificate on \(device.name)" : "Boot \(device.name) first")
        }
    }
}
