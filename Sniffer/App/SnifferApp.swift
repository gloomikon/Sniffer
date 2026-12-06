import SwiftUI

@main
struct SnifferApp: App {
    @State private var capture = CaptureController()

    var body: some Scene {
        Window("Sniffer", id: "main") {
            TrafficView(capture: capture)
                .frame(minWidth: 900, minHeight: 560)
                .task { await capture.start() }
        }
        .commands {
            CommandGroup(after: .pasteboard) {
                Button("Clear Session") { capture.store.clear() }
                    .keyboardShortcut("k", modifiers: .command)
            }
        }
    }
}
