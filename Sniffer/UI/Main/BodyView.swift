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
    /// Kept while moving between requests, so the same field can be followed from one to the next.
    @State private var search = TextSearch()

    /// The tree can't be searched: typing shows the text until the field is cleared.
    private var treeVisible: Bool { showsTree && search.query.isEmpty }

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

    private var searchBar: some View {
        TextSearchField(search: search, prompt: "Search body")
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }

    @ViewBuilder
    private func content(_ presentation: BodyPresentation) -> some View {
        VStack(spacing: 0) {
            switch presentation {
            case .empty:
                ContentUnavailableView("No body", systemImage: "doc")
            case .json(let text, let data, _):
                HStack {
                    Picker("Format", selection: Binding(get: { treeVisible }, set: { tree in
                        showsTree = tree
                        if tree { search.query = "" }
                    })) {
                        Text("Text").tag(false)
                        Text("Tree").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .controlSize(.small)
                    TextSearchField(search: search, prompt: showsTree ? "Search as text" : "Search body")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                if treeVisible {
                    JSONTreeView(data: data, key: key)
                } else {
                    CodeTextView(text, language: .json, search: search, accessibilityLabel: "JSON body")
                }
            case .text(let text, _):
                searchBar
                CodeTextView(text, search: search, accessibilityLabel: "Body")
            case .image(let data, let description, _):
                ImagePreview(data: data, description: description)
            case .binary(let hex, _):
                searchBar
                CodeTextView(hex, wrapsLines: false, search: search, accessibilityLabel: "Body in hex")
            case .multipart(let parts, _):
                MultipartView(parts: parts)
                    .id(key)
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
    @State private var enlarged = false

    var body: some View {
        VStack(spacing: 8) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                    .enlargeable(data: data, description: description, isPresented: $enlarged)
                    .accessibilityLabel("Image body")
            }
            Text(description)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: data) { image = await PreviewImage.load(data, maxPixelSize: 2048) }
    }
}

/// Downscaled previews: never decode a full captured image on the main actor.
enum PreviewImage {
    static func load(_ data: Data, maxPixelSize: Int) async -> NSImage? {
        let cgImage = await Task.detached(priority: .userInitiated) {
            BodyFormatter.thumbnail(data, maxPixelSize: maxPixelSize)
        }.value
        guard let cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

/// multipart/form-data: one card per part, each previewed by its type.
private struct MultipartView: View {
    let parts: [MultipartPart]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Text(parts.count == 1 ? "Multipart · 1 part" : "Multipart · \(parts.count) parts")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(parts) { part in
                    MultipartPartCard(part: part)
                }
            }
            .padding(10)
        }
    }
}

private struct MultipartPartCard: View {
    let part: MultipartPart
    @State private var image: NSImage?
    @State private var enlarged = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(part.name ?? "Part \(part.id + 1)")
                    .font(.callout.monospaced().weight(.semibold))
                if let filename = part.filename {
                    Text(filename)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text([part.contentType, BodyFormatter.format(part.size)].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .textSelection(.enabled)
            switch part.content {
            case .text(let text):
                Text(text.isEmpty ? "(empty)" : text)
                    .font(.callout.monospaced())
                    .foregroundStyle(text.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
                    .lineLimit(40)
            case .json(_, let colored):
                // Plain SwiftUI text, not a nested scroll view: the page scrolls as one.
                Text(colored)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .lineLimit(60)
            case .image(let data, let description):
                VStack(alignment: .leading, spacing: 4) {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: min(image.size.width, 360), maxHeight: min(image.size.height, 240), alignment: .leading)
                            .clipShape(.rect(cornerRadius: 4))
                            .enlargeable(data: data, description: description, title: part.filename ?? part.name,
                                         isPresented: $enlarged)
                            .accessibilityLabel("Image part \(part.filename ?? part.name ?? "")")
                    }
                    Text(description).font(.caption).foregroundStyle(.secondary)
                }
                .task(id: data) { image = await PreviewImage.load(data, maxPixelSize: 720) }
            case .binary:
                Text("Binary data, \(BodyFormatter.format(part.size))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if part.isCut {
                Text("Showing the start of this part.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
    }

    private var icon: String {
        switch part.content {
        case .text: "textformat"
        case .json: "curlybraces"
        case .image: "photo"
        case .binary: "doc"
        }
    }
}

private extension View {
    /// Click (or Return/Space with VoiceOver) opens the image in a larger viewer.
    func enlargeable(data: Data, description: String, title: String? = nil, isPresented: Binding<Bool>) -> some View {
        self
            .contentShape(.rect)
            .onTapGesture { isPresented.wrappedValue = true }
            .pointerStyle(.link)
            .help("Click to enlarge")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { isPresented.wrappedValue = true }
            .sheet(isPresented: isPresented) {
                ImageViewer(data: data, description: description, title: title)
            }
    }
}

/// A larger look at a captured image: fit to the window, or actual size with scrolling. Esc closes.
private struct ImageViewer: View {
    let data: Data
    let description: String
    let title: String?
    @State private var image: NSImage?
    @State private var actualSize = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(title ?? "Image").font(.headline).lineLimit(1)
                Text(description).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Picker("Zoom", selection: $actualSize) {
                    Text("Fit").tag(false)
                    Text("Actual Size").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            Group {
                if let image {
                    if actualSize {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: image)
                                .frame(width: image.size.width, height: image.size.height)
                        }
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: image.size.width, maxHeight: image.size.height)
                            .padding(12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(.black.opacity(0.25))
            .accessibilityLabel(title.map { "Image \($0)" } ?? "Image")
        }
        .frame(minWidth: 520, idealWidth: 900, minHeight: 400, idealHeight: 700)
        .task(id: data) {
            // Points = pixels, so "Actual Size" shows one image pixel per point.
            image = await PreviewImage.load(data, maxPixelSize: 4096)
        }
    }
}
