import AppKit
import MackerTransport
import SwiftUI
import UniformTypeIdentifiers

struct ImagesView: View {
    @Bindable var model: DesktopModel

    private enum Usage: String, CaseIterable {
        case all = "All"
        case inUse = "In Use"
        case unused = "Unused"

        func includes(_ image: ImageRow) -> Bool {
            self == .all || (self == .inUse) == image.inUse
        }
    }

    private enum SortOrder: String, CaseIterable {
        case newest = "Newest First"
        case oldest = "Oldest First"
        case name = "Name"
        case largest = "Largest First"

        func precedes(_ lhs: ImageRow, _ rhs: ImageRow) -> Bool {
            switch self {
            case .newest, .oldest:
                if lhs.createdAt != rhs.createdAt {
                    guard let left = lhs.createdAt else { return false }
                    guard let right = rhs.createdAt else { return true }
                    return self == .newest ? left > right : left < right
                }
            case .name:
                let comparison = lhs.name.localizedStandardCompare(rhs.name)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                let tagComparison = (lhs.tag ?? "—").localizedStandardCompare(rhs.tag ?? "—")
                if tagComparison != .orderedSame { return tagComparison == .orderedAscending }
            case .largest:
                if lhs.size != rhs.size { return lhs.size > rhs.size }
            }
            return lhs.id < rhs.id
        }
    }

    private enum AddImage: String, Identifiable {
        case pull, rootfs
        var id: Self { self }
    }

    @State private var usage = Usage.all
    @State private var sort = SortOrder.newest
    @State private var addImage: AddImage?
    @State private var rootfsArchive: URL?
    @Binding var deletion: ImageDeletion?

    private var canModify: Bool { model.canModifyResources }
    private var rows: [ImageRow] {
        model.images.filter { usage.includes($0) && $0.matches(model.search) }
            .sorted(by: sort.precedes)
    }

    var body: some View {
        let rows = self.rows
        imageList(rows)
            .modifier(ResourceHeader(
                kind: .images, subtitle: rows.count == 1 ? Text("1 image") : Text("\(rows.count) images"),
                search: $model.search
            ) {
                addMenu
                viewOptions
            })
            .onChange(of: rows.map(\.id)) { _, ids in
                if let selected = model.selectedResourceID, !ids.contains(selected) {
                    model.selectedResourceID = nil
                }
            }
            .sheet(item: $addImage) { kind in
                ImageSourceSheet(archive: kind == .rootfs ? rootfsArchive : nil, canSubmit: canModify) { operation in
                    model.performImageOperation(operation)
                }
            }
    }

    private var viewOptions: some View {
        Menu {
            Picker("Show Images", selection: $usage) {
                ForEach(Usage.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.inline)

            Picker("Sort By", selection: $sort) {
                ForEach(SortOrder.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
        } label: {
            Label(
                "Image View Options",
                systemImage: usage == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
            )
        }
        .help("Filter and sort images")
    }

    private var addMenu: some View {
        Menu {
            Button("Pull from Registry…", systemImage: "arrow.down.circle") { addImage = .pull }
            Button("Load Image Archive…", systemImage: "archivebox") {
                if let file = chooseArchive() { model.performImageOperation(.load(file)) }
            }
            Button("Import Root Filesystem…", systemImage: "folder.badge.plus") {
                if let file = chooseArchive() {
                    rootfsArchive = file
                    addImage = .rootfs
                }
            }
        } label: {
            Label("Add Image", systemImage: "plus")
        }
        .disabled(!canModify)
        .help("Pull or import an image")
    }

    private func imageList(_ rows: [ImageRow]) -> some View {
        List(selection: $model.selectedResourceID) {
            ForEach(rows) { image in
                ImageListRow(image: image, canModify: canModify) { deletion = $0 }
                    .tag(image.id)
            }
        }
        .listStyle(.inset)
        .contextMenu(forSelectionType: String.self) { selection in
            if let id = selection.first, let image = rows.first(where: { $0.id == id }) {
                ImageResourceActions(image: image, model: model, deletion: $deletion)
            }
        }
        .overlay {
            if rows.isEmpty {
                if !model.search.isEmpty {
                    ContentUnavailableView.search
                } else {
                    ContentUnavailableView("No \(usage == .all ? "" : usage.rawValue + " ")Images", systemImage: "square.stack")
                }
            }
        }
    }

    private func chooseArchive() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.tarArchive, .gzip]
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

struct ImageDeletion {
    let reference: String
    let isTag: Bool
    let platforms: [String]
}

private extension ImageRow {
    var deletionRequest: ImageDeletion? {
        guard !inUse, references.count <= 1 else { return nil }
        return ImageDeletion(reference: references.first?.id ?? id, isTag: false, platforms: platforms)
    }
}

struct ImageResourceActions: View {
    let image: ImageRow
    let model: DesktopModel
    @Binding var deletion: ImageDeletion?

    private var canModify: Bool { model.canModifyResources }

    var body: some View {
        if image.references.count == 1, let reference = image.references.first {
            Button("Copy Tag") { copy(reference.id) }
        } else if !image.references.isEmpty {
            Menu("Copy Tag") {
                ForEach(image.references) { reference in
                    Button(reference.displayReference) { copy(reference.id) }
                }
            }
        }
        Button("Copy Image ID") { copy(image.id) }
        Divider()
        Button("Export…") { export(image) }
            .disabled(!canModify)
        if image.references.count > 1 {
            Menu("Remove Tag") {
                ForEach(image.references) { reference in
                    Button(reference.displayReference, role: .destructive) {
                        deletion = ImageDeletion(reference: reference.id, isTag: true, platforms: [])
                    }
                }
            }
            .disabled(!canModify || image.inUse)
        } else {
            Button("Delete…", role: .destructive) { deletion = image.deletionRequest }
                .disabled(!canModify || image.deletionRequest == nil)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func export(_ image: ImageRow) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.tarArchive]
        let leaf = image.references.first?.name.split(separator: "/").last.map(String.init) ?? image.shortID
        panel.nameFieldStringValue = "\(leaf).tar"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        model.performImageOperation(.export(references: image.exportReferences, platform: image.platform, destination: destination))
    }
}

struct ImageListRow: View {
    let image: ImageRow
    let canModify: Bool
    let requestDeletion: (ImageDeletion) -> Void

    private var deleteHelp: String {
        if image.inUse { return "Image is referenced by a container" }
        if image.references.count > 1 { return "Remove extra tags before deleting this image" }
        return "Delete"
    }

    var body: some View {
        ResourceListRow(
            icon: imageIcon
                .help("\(image.containerCount) containers reference this image, including stopped containers."),
            title: imageTitle,
            subtitle: sizeAndAgeText
        ) {
            HStack(spacing: 4) {
                if let first = image.platforms.first, first != image.runtimePlatform || image.platforms.count > 1 {
                    HStack(spacing: 4) {
                        ForEach(image.platforms.prefix(2), id: \.self) { platform in
                            PlatformTag(text: image.platformLabel(platform), tint: PlatformTag.color(for: platform))
                        }
                        if image.platforms.count > 2 {
                            PlatformTag(text: "+\(image.platforms.count - 2)", tint: .secondary)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Platforms: \(image.platformText)")
                    .help(image.platformText)
                }
                let deletion = image.deletionRequest
                resourceRowIconButton("trash", help: deleteHelp, label: "Delete \(image.name)", enabled: canModify && deletion != nil) {
                    if let deletion { requestDeletion(deletion) }
                }
            }
        }
        .help(image.references.isEmpty ? image.name : image.references.map(\.displayReference).joined(separator: "\n"))
        .accessibilityValue(image.inUse ? Text("In Use") : Text("Unused"))
    }

    @ViewBuilder private var imageIcon: some View {
        if let asset = image.iconAssetName {
            Image(asset)
                .resizable()
                .scaledToFit()
                .saturation(image.inUse ? 1 : 0)
                .opacity(image.inUse ? 1 : 0.55)
        } else {
            Image(systemName: "square.stack")
                .font(.system(size: 20))
                .foregroundStyle(image.inUse ? Color.accentColor : Color.secondary.opacity(0.7))
        }
    }

    private var imageTitle: Text {
        let name = Text(verbatim: image.name).fontWeight(.medium)
        guard let tag = image.tag else { return name }
        let suffix = Text(verbatim: ":\(tag)").foregroundStyle(.secondary)
        return Text("\(name)\(suffix)")
    }

    private var sizeAndAgeText: String {
        let size = ByteCountFormatter.string(fromByteCount: image.size, countStyle: .file)
        guard let date = image.createdAt else { return size }
        let age = date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        return "\(size) · \(age)"
    }
}

private struct PlatformTag: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.17), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(0.35)) }
            .fixedSize()
    }

    static func color(for platform: String) -> Color {
        switch platform.split(separator: "/").dropFirst().first {
        case "arm64": .teal
        case "amd64": .indigo
        case "arm": .green
        case "386": .orange
        default: .secondary
        }
    }
}

private struct ImageSourceSheet: View {
    let archive: URL?
    let canSubmit: Bool
    let submit: (DesktopDaemonClient.ImageOperation) -> Void
    @FocusState private var focusedReference: Bool
    @State private var reference = ""
    @State private var platform = ""
    @State private var customPlatform = ""
    @State private var tag = ""

    private var name: String { reference.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var selectedPlatform: String? {
        let value = (platform == "custom" ? customPlatform : platform).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private var platformTitle: String {
        switch platform {
        case "": "Auto"
        case "custom": "Custom…"
        default: platform
        }
    }

    var body: some View {
        AppDialog(
            title: archive == nil ? "Pull Image" : "Import Root Filesystem",
            symbol: archive == nil ? "arrow.down.circle" : "folder.badge.plus",
            primaryTitle: archive == nil ? "Pull" : "Import",
            message: archive == nil ? "Download an image from a container registry." : "Create an image from a filesystem archive.",
            canConfirm: canSubmit && !name.isEmpty && (platform != "custom" || selectedPlatform != nil),
            onConfirm: confirm
        ) {
            AppDialogForm {
                if let archive {
                    AppDialogSection {
                        AppDialogField(title: "Archive", detail: "For an exported image, use Load Image Archive.") {
                            Text(verbatim: archive.lastPathComponent)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(archive.lastPathComponent)
                        }
                    }
                    AppDialogSection {
                        AppDialogField(title: "Repository") {
                            TextField("Repository", text: $reference, prompt: Text("my-image"))
                                .focused($focusedReference)
                        }
                        AppDialogField(title: "Tag") {
                            TextField("Tag", text: $tag, prompt: Text("latest"))
                        }
                        AppDialogField(title: "Platform") {
                            TextField("Platform", text: $platform, prompt: Text("Daemon default"))
                        }
                    }
                } else {
                    AppDialogSection {
                        AppDialogField(title: "Image", detail: "Defaults to latest if no tag is specified.") {
                            TextField("Image Reference", text: $reference, prompt: Text("alpine:3.24"))
                                .focused($focusedReference)
                        }
                        AppDialogField(title: "Platform", detail: "Running linux/amd64 requires Linux Rosetta.") {
                            AppDialogPicker(title: "Platform", selectedTitle: platformTitle, selection: $platform) {
                                Text("Auto").tag("")
                                Text("linux/arm64").tag("linux/arm64")
                                Text("linux/amd64").tag("linux/amd64")
                                Text("Custom…").tag("custom")
                            }
                        }
                        if platform == "custom" {
                            AppDialogField(title: "Custom Platform") {
                                TextField("Custom Platform", text: $customPlatform, prompt: Text("linux/amd64"))
                            }
                        }
                    }
                }
            }
        }
        .defaultFocus($focusedReference, true)
    }

    private func confirm() {
        if let archive {
            let trimmedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            submit(.importRootfs(archive, repository: name, tag: trimmedTag.isEmpty ? "latest" : trimmedTag, platform: selectedPlatform))
        } else {
            submit(.pull(reference: name, platform: selectedPlatform))
        }
    }
}
