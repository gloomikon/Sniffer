import SwiftUI

/// Certificate → Install Certificate on Android → Devices & Emulators…: copies the certificate to a device,
/// opens its settings, and lists what is left to do by hand.
struct AndroidCertificatesView: View {
    let certificates: CertificateController
    /// Sniffer's proxy port.
    let port: Int

    @State private var devices: [AndroidDevices.Device]?
    @State private var adbMissing = false
    @State private var error: String?
    @State private var busy: Set<String> = []
    @State private var sent: Set<String> = []

    private static let configFile = """
    <?xml version="1.0" encoding="utf-8"?>
    <network-security-config>
        <debug-overrides>
            <trust-anchors>
                <certificates src="user" />
            </trust-anchors>
        </debug-overrides>
    </network-security-config>
    """
    private static let manifestAttribute = "android:networkSecurityConfig=\"@xml/network_security_config\""

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Install Sniffer's root certificate on Android")
                    .font(.headline)
                Text("Sniffer copies the certificate and opens Settings. Android makes you confirm the rest on the device.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                KeychainWaitNote(certificates: certificates)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)

            Divider()
            deviceList
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) { steps }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }

            Divider()
            HStack {
                Button("Refresh") { Task { await refresh() } }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                Spacer()
            }
            .padding(12)
        }
        .frame(minWidth: 560, minHeight: 520)
        .task { await refresh() }
    }

    @ViewBuilder
    private var deviceList: some View {
        Group {
            if adbMissing {
                QuietMessage(title: "adb wasn't found", detail: "Install Android Studio (or the Android SDK Platform-Tools), then click Refresh.")
            } else if let devices {
                if devices.isEmpty {
                    QuietMessage(title: "No Android devices", detail: "Start an emulator, or connect a device with USB debugging on, then click Refresh.")
                } else {
                    List(devices) { row($0) }
                        .listStyle(.plain)
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 130)
    }

    private func row(_ device: AndroidDevices.Device) -> some View {
        HStack(spacing: 10) {
            Image(systemName: device.isEmulator ? "desktopcomputer" : "smartphone")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading) {
                Text(device.name)
                Text(device.id).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch device.state {
            case .ready:
                if busy.contains(device.id) {
                    ProgressView().controlSize(.small)
                } else if sent.contains(device.id) {
                    Label("Copied: finish on the device", systemImage: "checkmark.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Button(sent.contains(device.id) ? "Install Again" : "Install Certificate") { Task { await install(on: device) } }
                    .disabled(certificates.status != .ready || busy.contains(device.id))
            case .unauthorized:
                Text("Allow USB debugging on the device").font(.callout).foregroundStyle(.orange)
            case .offline:
                Text("Offline").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var steps: some View {
        section("1. Confirm on the device") {
            Text("Encryption & credentials → Install a certificate → CA certificate → Install anyway → **\(AndroidDevices.certificateName)**")
            Text("The names can differ a little between devices. Searching Settings for “CA certificate” also finds it. To remove it later: Encryption & credentials → User credentials or Trusted credentials → User.")
                .foregroundStyle(.secondary)
        }
        section("2. Let your app trust it (debug builds)") {
            Text("Android apps ignore installed certificates unless they opt in. Add `res/xml/network_security_config.xml`:")
            snippet(Self.configFile)
            Text("and on `<application>` in the manifest:")
            snippet(Self.manifestAttribute)
        }
        section("3. Send the traffic to Sniffer") {
            Text("On an emulator, set the Wi-Fi network's proxy to Manual: host **10.0.2.2**, port **\(String(port))**. Set it back to None when you're done: without Sniffer running, the device has no internet.")
            Text("On a USB device, run this first and use host **127.0.0.1** instead:")
            snippet("adb reverse tcp:\(port) tcp:\(port)")
            Text("Until you undo it, every app on that device can reach this Mac's network through Sniffer. To undo:")
            snippet("adb reverse --remove tcp:\(port)")
            Text("Sniffer sees the emulator (or adb) as the client, not the single app. Turn SSL Proxying on for your domain.")
                .foregroundStyle(.secondary)
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func snippet(_ text: String) -> some View {
        HStack(alignment: .top) {
            Text(verbatim: text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { Pasteboard.copy(text) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy")
                .accessibilityLabel("Copy")
        }
        .padding(8)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
    }

    private func refresh() async {
        do {
            devices = try await Task.detached { try AndroidDevices.devices() }.value
            adbMissing = false
            error = nil
        } catch AndroidDevices.Failure.adbMissing {
            adbMissing = true
        } catch {
            devices = devices ?? []
            self.error = error.localizedDescription
        }
    }

    private func install(on device: AndroidDevices.Device) async {
        busy.insert(device.id)
        defer { busy.remove(device.id) }
        do {
            try await certificates.sendCertificate(to: device)
            sent.insert(device.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
