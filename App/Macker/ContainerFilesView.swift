import AppKit
import SwiftUI

struct ContainerFilesView: View {
    let model: DesktopModel
    let row: ResourceRow

    @State private var path = "/"
    @State private var files: [DesktopDaemonClient.ContainerFile] = []
    @State private var selection: String?
    @State private var previewFile: DesktopDaemonClient.ContainerFile?
    @State private var preview: String?
    @State private var previewNote: String?
    @State private var error: String?
    @State private var loading = true
    @State private var reloadCount = 0
    @State private var downloadError: String?

    private var selectedFile: DesktopDaemonClient.ContainerFile? {
        files.first { $0.id == selection && $0.mode.first == "-" }
    }

    var body: some View {
        Group {
            if !row.isRunning {
                ContainerNotRunningView(row: row, model: model)
            } else {
                browser
            }
        }
        .task(id: "\(row.id)-\(row.isRunning)-\(path)-\(reloadCount)") {
            await reload()
        }
        .task(id: previewFile) { await loadPreview(previewFile) }
        .appErrorDialog("Download Failed", message: $downloadError)
    }

    private var browser: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    navigate(to: parent(path))
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(path == "/")
                .help("Enclosing Folder")
                Text(path)
                    .font(.caption.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                Button {
                    reloadCount += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(loading)
                .help("Reload")
                Button {
                    if let selectedFile { download(selectedFile) }
                } label: {
                    Image(systemName: "square.and.arrow.down")
                }
                .disabled(selectedFile == nil || loading)
                .help("Download")
            }
            .buttonStyle(.borderless)
            .padding(8)
            Divider()
            if loading && files.isEmpty {
                ProgressView("Loading Files…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error, files.isEmpty {
                ContentUnavailableView {
                    Label("Files Unavailable", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { reloadCount += 1 }
                }
            } else {
                List(files, selection: $selection) { file in
                    Label {
                        HStack {
                            Text(verbatim: file.name)
                            Spacer()
                            if !file.isDirectory {
                                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                    } icon: {
                        FileBrowserIcon(name: file.name, isDirectory: file.isDirectory, isSymlink: file.isSymlink)
                    }
                    .tag(file.id)
                }
                .listStyle(.inset)
                .contextMenu(forSelectionType: String.self) { ids in
                    if let file = files.first(where: { ids.contains($0.id) }) {
                        if file.isDirectory {
                            Button("Open") { open(file) }
                        } else if file.isSymlink {
                            Button("Open as Folder") { navigate(to: file.path) }
                            Button("Preview") {
                                selection = file.id
                                previewFile = file
                            }
                            Button("Download…") { download(file) }
                        } else if file.mode.first == "-" {
                            Button("Preview") { open(file) }
                            Button("Download…") { download(file) }
                        }
                    }
                } primaryAction: { ids in
                    if let file = files.first(where: { ids.contains($0.id) }) { open(file) }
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
                } else if let previewNote {
                    Divider()
                    Text(previewNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
            }
        }
        .onChange(of: selection) { _, id in
            if id != previewFile?.id { previewFile = nil }
        }
    }

    private func open(_ file: DesktopDaemonClient.ContainerFile) {
        if file.isDirectory || file.isSymlink {
            navigate(to: file.path)
        } else if file.mode.first == "-" {
            selection = file.id
            previewFile = file
        }
    }

    private func navigate(to directory: String) {
        selection = nil
        previewFile = nil
        files = []
        error = nil
        loading = true
        path = directory
    }

    private func parent(_ path: String) -> String {
        if path == "/" { return "/" }
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func reload() async {
        guard row.isRunning else { return }
        loading = true
        do {
            let loaded = try await model.listContainerDirectory(row.id, path: path)
            guard !Task.isCancelled else { return }
            files = loaded
            if let selection, !loaded.contains(where: { $0.id == selection }) { self.selection = nil }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            files = []
            selection = nil
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func loadPreview(_ file: DesktopDaemonClient.ContainerFile?) async {
        preview = nil
        previewNote = nil
        guard let file else { return }
        if file.size > 256 * 1024 {
            previewNote = "File is too large to preview. Use Download."
            return
        }
        do {
            let data = try await model.readContainerFile(row.id, path: file.path, limit: 256 * 1024)
            guard !Task.isCancelled else { return }
            if let text = String(data: data, encoding: .utf8), !text.contains("\0") {
                preview = text
            } else {
                previewNote = "Binary file. Use Download to save a copy."
            }
        } catch {
            guard !Task.isCancelled else { return }
            previewNote = error.localizedDescription
        }
    }

    private func download(_ file: DesktopDaemonClient.ContainerFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await model.downloadContainerFile(row.id, path: file.path, to: url)
            } catch {
                downloadError = error.localizedDescription
            }
        }
    }
}
