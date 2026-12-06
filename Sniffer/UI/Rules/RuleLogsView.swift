import SnifferRules
import SwiftUI

/// `console.log` output and rule errors, newest last.
struct RuleLogsView: View {
    let rules: RulesController
    let selectedRuleID: String?

    @AppStorage("ruleLogsOnlySelected") private var onlySelected = false

    private var entries: [RuleLogEntry] {
        guard onlySelected, let selectedRuleID else { return rules.logs }
        return rules.logs.filter { $0.ruleID == selectedRuleID }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Log").font(.headline)
                Spacer()
                Toggle("Only selected rule", isOn: $onlySelected)
                    .toggleStyle(.checkbox)
                    .disabled(selectedRuleID == nil)
                    .accessibilityLabel("Show only the selected rule's log")
                Button {
                    rules.clearLogs()
                } label: {
                    Label("Clear", systemImage: "trash")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Clear the log")
                .accessibilityLabel("Clear log")
                .disabled(rules.logs.isEmpty)
            }
            .controlSize(.small)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            let entries = self.entries
            if entries.isEmpty {
                Text("Script output (console.log) and rule errors appear here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(entries) {
                    TableColumn("Time") { entry in
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 70, max: 90)
                    TableColumn("Rule") { Text($0.ruleName).lineLimit(1) }
                        .width(min: 80, ideal: 160, max: 260)
                    TableColumn("Message") { entry in
                        Text(entry.message)
                            .font(.callout.monospaced())
                            .foregroundStyle(color(entry.level))
                            .lineLimit(3)
                            .help(entry.message)
                    }
                }
                .tableStyle(.inset(alternatesRowBackgrounds: true))
            }
        }
    }

    private func color(_ level: RuleLogLevel) -> Color {
        switch level {
        case .info: .primary
        case .warning: .orange
        case .error: .red
        }
    }
}
