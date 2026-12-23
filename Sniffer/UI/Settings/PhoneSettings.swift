import CoreImage.CIFilterBuiltins
import SnifferLink
import SwiftUI

/// Pairing with Sniffer on an iPhone.
struct PhoneSettings: View {
    let phone: PhoneLink
    let agentAccess: Bool
    @State private var confirmingUnpair = false
    @State private var confirmingNewCode = false

    var body: some View {
        Form {
            if let code = phone.codeToScan {
                Section {
                    VStack(spacing: 14) {
                        if let image = Self.qrCode(code.text) {
                            Image(nsImage: image)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 220, height: 220)
                                .padding(12)
                                .background(.white, in: .rect(cornerRadius: 12))
                                .accessibilityLabel("Pairing QR code")
                        }
                        Text("Scan this code with the Camera on your iPhone, or in Sniffer there: Settings, Connect to Mac.")
                            .multilineTextAlignment(.center)
                        Text("Both must be on the same Wi-Fi. Don't share the code: it gives access to this link.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                Section {
                    status
                    Button("Cancel Pairing") { phone.unpair() }
                }
            } else if phone.isPaired {
                Section {
                    status
                    if phone.status != .connected, let lastSeen = phone.lastSeen {
                        LabeledContent("Last connected") { Text(lastSeen, format: .relative(presentation: .named)) }
                    }
                    if phone.waitingEdits > 0 {
                        LabeledContent("Rewrites waiting") { Text("\(phone.waitingEdits). Open Sniffer on the iPhone.") }
                    }
                    LabeledContent("Requests received") {
                        HStack {
                            Text(phone.requestCount, format: .number)
                            if phone.requestCount > 0 { Button("Clear") { phone.clearTraffic() } }
                        }
                    }
                    if !agentAccess {
                        Label("Agents can't see the iPhone yet: turn on agent access in the Agent tab.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                Section {
                    Button("Pair Again…") { confirmingNewCode = true }
                        .confirmationDialog("Show a new code?", isPresented: $confirmingNewCode) {
                            Button("Show New Code") { phone.pair() }
                        } message: {
                            Text("The iPhone paired now is disconnected. Its requests and the rewrites it has not received yet are removed from this Mac.")
                        }
                    Button("Unpair iPhone…", role: .destructive) { confirmingUnpair = true }
                        .confirmationDialog("Unpair this iPhone?", isPresented: $confirmingUnpair) {
                            Button("Unpair", role: .destructive) { phone.unpair() }
                        } message: {
                            Text("Its requests and the rewrites it has not received yet are removed from this Mac. Rewrites already on the iPhone stay there.")
                        }
                } footer: {
                    Text("Requests from the iPhone are kept in memory until Sniffer quits.")
                }
            } else {
                Section {
                    Text("Let a coding agent on this Mac see what your iPhone captures and make rewrites for it.")
                    Button { phone.pair() } label: { Text("Pair iPhone").bold().foregroundStyle(.white) }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                    if let failure = phone.pairingFailure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                } footer: {
                    Text("Sniffer then listens on your local network. The connection is encrypted, and only the iPhone that scanned the code can connect.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var status: some View {
        LabeledContent("Status") {
            switch phone.status {
            case .off: dot("Off", .secondary)
            case .waiting: dot(phone.codeToScan == nil ? "Not connected. Open Sniffer on the iPhone." : "Waiting for the iPhone", .orange)
            case .connected: dot("Connected", .green)
            case .failed(let reason):
                Text("Can't listen on the local network. Check System Settings, Privacy & Security, Local Network. (\(reason))")
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private func dot(_ text: String, _ color: Color) -> some View {
        Label(text, systemImage: "circle.fill").labelStyle(StatusDotLabelStyle(color: color))
    }

    private static func qrCode(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        guard let output = filter.outputImage, let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: output.extent.size)
    }
}
