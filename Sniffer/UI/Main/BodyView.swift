import AppKit
import SnifferCore
import SwiftUI

/// A body formatted off the main actor: JSON (text or tree), image, text, or hex.
struct BodyView: View {
    let message: SnifferCore.Body
    let headers: [Header]
    let key: String

    @State private var presentation: BodyPresentation?
    @AppStorage("jsonShowsTree") private var showsTree = false

    var body: some View {
        Group {
            if let presentation {
                content(presentation)
            } else {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(key)-\(message.totalSize)-\(message.data.count)") {
            let captured = message
            let headers = headers
            let result = await Task.detached(priority: .userInitiated) {
                BodyFormatter.present(captured, headers: headers)
            }.value
            guard !Task.isCancelled else { return }
            presentation = result
        }
    }

    @ViewBuilder
    private func content(_ presentation: BodyPresentation) -> some View {
        VStack(spacing: 0) {
            switch presentation {
            case .empty:
                ContentUnavailableView("No body", systemImage: "doc")
            case .json(let text, let data, _):
                HStack {
                    Picker("Format", selection: $showsTree) {
                        Text("Text").tag(false)
                        Text("Tree").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                    Spacer()
                    Text("JSON").font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                if showsTree {
                    JSONTreeView(data: data, key: key)
                } else {
                    CodeTextView(text, accessibilityLabel: "JSON body")
                }
            case .text(let text, _):
                CodeTextView(text, accessibilityLabel: "Body")
            case .image(let data, let description, _):
                ImagePreview(data: data, description: description)
            case .binary(let hex, _):
                CodeTextView(hex, wrapsLines: false, accessibilityLabel: "Body in hex")
            }
            ForEach(presentation.notes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
            }
        }
    }
}

private struct JSONTreeView: View {
    let data: Data
    let key: String
    @State private var tree: (root: JSONNode, truncated: Bool)?

    var body: some View {
        Group {
            if let tree {
                VStack(spacing: 0) {
                    list(tree.root)
                    if tree.truncated {
                        Text("The tree shows the first \(BodyFormatter.treeNodeLimit) values.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(4)
                    }
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(key)-\(data.count)") {
            let data = data
            tree = await Task.detached(priority: .userInitiated) { BodyFormatter.tree(data) }.value
        }
    }

    private func list(_ root: JSONNode) -> some View {
        List {
            if let children = root.children {
                OutlineGroup(children, children: \.children) { node in
                    row(node)
                }
            } else {
                row(root)
            }
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 18)
    }

    private func row(_ node: JSONNode) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(node.key)
                .foregroundStyle(.secondary)
            Text(node.value)
                .foregroundStyle(node.isContainer ? .secondary : .primary)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        .font(.callout.monospaced())
    }
}

private struct ImagePreview: View {
    let data: Data
    let description: String
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 8) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                    .accessibilityLabel("Image body")
            }
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: data.count) { image = NSImage(data: data) }
    }
}
