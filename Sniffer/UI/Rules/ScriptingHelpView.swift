import SwiftUI

/// The bundled SCRIPTING.md, shown as text.
struct ScriptingHelpView: View {
    private static let text: String = {
        guard let url = Bundle.main.url(forResource: "SCRIPTING", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "SCRIPTING.md is missing from this build."
        }
        return text
    }()

    var body: some View {
        CodeTextView(Self.text, language: .javascript, accessibilityLabel: "Scripting help")
    }
}

/// Opens the Scripting Help window.
struct ScriptingHelpButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Scripting Help") { openWindow(id: WindowID.scriptingHelp) }
    }
}
