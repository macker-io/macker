import AppKit
import SwiftUI

struct VolumeFilesView: View {
    let model: DesktopModel
    let row: ResourceRow

    @State private var access: VolumeFiles?
    @State private var path: [String] = []
    @State private var entries: [VolumeFiles.Entry] = []
    @State private var selection: String?
    @State private var previewName: String?
    @State private var downloadError: String?

    private var selectedFile: VolumeFiles.Entry? {
        entries.first { $0.id == selection && $0.kind == .file }
    }
    @State private var preview: String?
    @State private var previewError: String?
    @State private var error: String?
    @State private var loading = true
    @State private var reloadCount = 0

    private struct Request: Equatable {
        let path: [String]
        let reloadCount: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button("Enclosing Folder", systemImage: "chevron.left") {
                    navigate(to: Array(path.dropLast()))
                }
                .disabled(path.isEmpty)
                .help("Enclosing Folder")
                Text(verbatim: "/" + path.joined(separator: "/"))
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Reload", systemImage: "arrow.clockwise") { reloadCount += 1 }
                    .disabled(loading)
                    .help("Reload")
                Button("Download", systemImage: "square.and.arrow.down") {
                    if let selectedFile { download(selectedFile) }
                }
                .disabled(loading || selectedFile == nil)
                .help("Download")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(8)
            Divider()
            if loading {
                ProgressView("Loading Files…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                ContentUnavailableView {
                    Label("Files Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { reloadCount += 1 }
                }
            } else if entries.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            } else {
                fileList
            }
        }
        .task(id: Request(path: path, reloadCount: reloadCount)) { await load(path) }
        .task(id: previewName) { await loadPreview() }
        .onChange(of: selection) { _, id in
            if id != previewName { previewName = nil }
        }
        .appErrorDialog("Download Failed", message: $downloadError)
    }

    private func open(_ entry: VolumeFiles.Entry) {
        if entry.kind == .directory {
            navigate(to: path + [entry.name])
        } else if entry.kind == .file {
            selection = entry.id
            previewName = entry.id
        }
    }

    private func loadPreview() async {
        preview = nil
        previewError = nil
        guard let previewName, let access else { return }
        let directory = path
        do {
            let text = try await Task.detached(priority: .utility) {
                try access.preview(directory, file: previewName)
            }.value
            guard !Task.isCancelled else { return }
            preview = text
        } catch {
            guard !Task.isCancelled else { return }
            previewError = error.localizedDescription
        }
    }

    private func download(_ entry: VolumeFiles.Entry) {
        guard let access, entry.kind == .file else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let directory = path
        Task {
            do {
                try await Task.detached(priority: .utility) {
                    try access.download(directory, file: entry.name, to: destination)
                }.value
            } catch {
                downloadError = error.localizedDescription
            }
        }
    }

    private var fileList: some View {
        VStack(spacing: 0) {
            List(entries, selection: $selection) { entry in
                Label {
                    HStack {
                        Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if entry.kind == .file {
                            Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                } icon: {
                    FileBrowserIcon(name: entry.name, isDirectory: entry.kind == .directory, isSymlink: entry.kind == .link)
                }
                .tag(entry.id)
            }
            .listStyle(.inset)
            .contextMenu(forSelectionType: String.self) { ids in
                if let entry = entries.first(where: { ids.contains($0.id) }) {
                    if entry.kind == .directory {
                        Button("Open") { open(entry) }
                    } else if entry.kind == .file {
                        Button("Preview") { open(entry) }
                        Button("Download…") { download(entry) }
                    }
                }
            } primaryAction: { ids in
                if let entry = entries.first(where: { ids.contains($0.id) }) { open(entry) }
            }
            if let preview {
                Divider()
                ScrollView {
                    Text(verbatim: preview)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(minHeight: 80, maxHeight: 160)
            } else if let previewError {
                Divider()
                Text(previewError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
        }
    }

    private func navigate(to directory: [String]) {
        selection = nil
        previewName = nil
        loading = true
        path = directory
    }

    private func load(_ directory: [String]) async {
        loading = true
        selection = nil
        do {
            let source: VolumeFiles
            if let access {
                source = access
            } else {
                source = try await model.volumeFiles(row)
            }
            try Task.checkCancellation()
            let items = try await Task.detached(priority: .utility) { try source.list(directory) }.value
            guard !Task.isCancelled else { return }
            access = source
            entries = items
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            access = nil
            self.error = error.localizedDescription
        }
        loading = false
    }
}

struct CreateVolumeSheet: View {
    @FocusState private var focusedName: Bool
    @State private var name = ""
    let model: DesktopModel
    var cloneSource: ResourceRow? = nil

    private var draft: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var invalidName: Bool {
        guard let first = draft.first else { return false }
        return !(first.isLetter || first.isNumber) || !draft.allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-"
        }
    }
    private var alreadyExists: Bool { model.resources[.volumes]?.contains { $0.id == draft } == true }
    private var nameDetail: String? {
        if alreadyExists { return "A volume with this name already exists." }
        if invalidName { return "Start with a letter or number. Use only letters, numbers, periods, hyphens, or underscores." }
        return cloneSource == nil ? "Optional. Leave blank to generate a name." : nil
    }

    var body: some View {
        AppDialog(
            title: cloneSource == nil ? "Create Volume" : "Clone Volume",
            symbol: cloneSource == nil ? "externaldrive.badge.plus" : "plus.square.on.square",
            primaryTitle: cloneSource == nil ? "Create" : "Clone",
            message: cloneSource.map { "Copy the files in “\($0.name)” to a new volume." } ?? "Create a local volume for container data.",
            canConfirm: model.canModifyResources && !invalidName && !alreadyExists && (cloneSource == nil || !draft.isEmpty)
        ) {
            if let cloneSource {
                model.cloneVolume(cloneSource.id, as: draft)
            } else {
                model.createVolume(draft)
            }
        } content: {
            AppDialogForm {
                AppDialogSection {
                    AppDialogField(title: "Name", detail: nameDetail, detailIsWarning: alreadyExists || invalidName) {
                        TextField("Name", text: $name, prompt: Text(cloneSource == nil ? "Automatic" : "New volume name"))
                            .focused($focusedName)
                    }
                }
            }
        }
        .defaultFocus($focusedName, true)
    }
}
