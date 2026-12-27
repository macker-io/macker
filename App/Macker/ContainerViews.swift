import AppKit
import SwiftUI

struct ContainerDeletion {
    let id: String
    let name: String
    let isRunning: Bool
}

enum ContainerDetailTab: String, CaseIterable, Identifiable {
    case info = "Info"
    case stats = "Stats"
    case logs = "Logs"
    case terminal = "Terminal"
    case files = "Files"
    var id: Self { self }
}

/// Stats, Terminal, and Files need a live container, matching OrbStack.
struct ContainerNotRunningView: View {
    let row: ResourceRow
    let model: DesktopModel

    var body: some View {
        ContentUnavailableView {
            Label("Container Not Running", systemImage: "moon.zzz")
        } actions: {
            Button("Start") { model.performContainerOperation(.start, container: row.id) }
                .disabled(!model.canModifyResources)
        }
    }
}

/// Shared by the list context menu and the detail toolbar menu.
struct ContainerResourceActions: View {
    let row: ResourceRow
    let model: DesktopModel
    @Binding var deletion: ContainerDeletion?
    var showLogs: (() -> Void)?

    private var canModify: Bool { model.canModifyResources }

    var body: some View {
        if row.isRunning {
            Button("Stop", systemImage: "stop.fill") { model.performContainerOperation(.stop, container: row.id) }
                .disabled(!canModify)
            Button("Restart", systemImage: "arrow.clockwise") { model.performContainerOperation(.restart, container: row.id) }
                .disabled(!canModify)
        } else {
            Button("Start", systemImage: "play.fill") { model.performContainerOperation(.start, container: row.id) }
                .disabled(!canModify)
        }
        if let showLogs {
            Button("Show Logs", systemImage: "text.alignleft") { showLogs() }
        }
        Divider()
        Button("Copy Name") { copy(row.name) }
        Button("Copy Container ID") { copy(row.id) }
        Divider()
        Button("Delete…", role: .destructive) {
            deletion = ContainerDeletion(id: row.id, name: row.name, isRunning: row.isRunning)
        }
        .disabled(!canModify)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

/// Inline row controls. Stopped: Start and Delete. Running: Browser (published TCP only), Stop, and Delete.
struct ContainerRowActions: View {
    let row: ResourceRow
    let model: DesktopModel
    @Binding var deletion: ContainerDeletion?

    var body: some View {
        HStack(spacing: 4) {
            if row.isRunning {
                browseControl
                resourceRowIconButton("stop.fill", help: "Stop", label: "Stop \(row.name)", enabled: model.canModifyResources) {
                    model.performContainerOperation(.stop, container: row.id)
                }
            } else {
                resourceRowIconButton("play.fill", help: "Start", label: "Start \(row.name)", enabled: model.canModifyResources) {
                    model.performContainerOperation(.start, container: row.id)
                }
            }
            resourceRowIconButton("trash", help: "Delete", label: "Delete \(row.name)", enabled: model.canModifyResources) {
                deletion = ContainerDeletion(id: row.id, name: row.name, isRunning: row.isRunning)
            }
        }
    }

    @ViewBuilder private var browseControl: some View {
        let urls = row.browseURLs
        if urls.count == 1, let url = urls.first {
            resourceRowIconButton("globe", help: "Open \(url.absoluteString)", label: "Open \(row.name) in Browser", enabled: true) {
                NSWorkspace.shared.open(url)
            }
        } else if urls.count > 1 {
            Menu {
                ForEach(urls, id: \.absoluteString) { url in
                    Button(url.absoluteString) { NSWorkspace.shared.open(url) }
                }
            } label: {
                Image(systemName: "globe")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help("Open a published port")
            .accessibilityLabel("Open \(row.name) in Browser")
        }
    }
}

struct ContainerLogsView: View {
    static let windowID = "container-logs"

    let model: DesktopModel
    let containerID: String
    var showsWindowButton = true

    @Environment(\.openWindow) private var openWindow
    @State private var lines: [DesktopDaemonClient.LogLine] = []
    @State private var error: String?
    @State private var loaded = false
    @State private var activeLoads = 0
    @State private var loadGeneration = 0
    @State private var scrollVersion = 0
    @State private var filter = ""

    private var loading: Bool { activeLoads > 0 }

    private var container: ResourceRow? {
        model.resources[.containers]?.first { $0.id == containerID }
    }

    private var filtered: [DesktopDaemonClient.LogLine] {
        filter.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(filter) }
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: "\(containerID)-\(container?.isRunning ?? false)") {
            await poll()
        }
    }

    private var controls: some View {
        HStack(spacing: 6) {
            TextField("Filter", text: $filter, prompt: Text("Filter Lines"))
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Filter log lines")
            Button {
                Task { await load() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(loading)
            .help("Reload logs")
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(filtered.map(\.text).joined(separator: "\n"), forType: .string)
            } label: {
                Label("Copy", systemImage: "document.on.document")
            }
            .disabled(filtered.isEmpty)
            .help(filter.isEmpty ? "Copy all lines" : "Copy matching lines")
            if showsWindowButton {
                Button {
                    openWindow(id: Self.windowID, value: containerID)
                } label: {
                    Label("Open in New Window", systemImage: "macwindow.badge.plus")
                }
                .help("Open logs in a new window")
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(8)
    }

    @ViewBuilder private var content: some View {
        if !loaded {
            ProgressView("Loading Logs…")
        } else if lines.isEmpty, let error {
            ContentUnavailableView {
                Label("Logs Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { Task { await load() } }
                    .disabled(loading)
            }
        } else if lines.isEmpty {
            ContentUnavailableView {
                Label("No Logs", systemImage: "text.alignleft")
            } description: {
                Text("This container hasn't written to stdout or stderr.")
            }
        } else if filtered.isEmpty {
            ContentUnavailableView.search(text: filter)
        } else {
            logList
                .overlay(alignment: .bottom) {
                    if let error {
                        Label("Refresh failed: \(error)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .frame(maxWidth: .infinity)
                            .background(.regularMaterial)
                    }
                }
        }
    }

    private var logList: some View {
        let rows = filtered
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { line in
                        Text(verbatim: line.text.isEmpty ? " " : line.text)
                            .font(.caption.monospaced())
                            .foregroundStyle(line.isError ? Color.orange : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .textSelection(.enabled)
                .padding(8)
            }
            // A shorter filtered list must not keep the old scroll offset past its end.
            .id(filter)
            .onAppear { proxy.scrollTo(rows.last?.id, anchor: .bottom) }
            .onChange(of: scrollVersion) { _, _ in
                if filter.isEmpty { proxy.scrollTo(lines.last?.id, anchor: .bottom) }
            }
        }
    }

    /// Running containers keep producing output; re-read the tail while this view is visible.
    private func poll() async {
        while !Task.isCancelled {
            await load()
            guard container?.isRunning == true else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
        }
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        activeLoads += 1
        defer { activeLoads -= 1 }
        do {
            let fetched = try await model.fetchContainerLogs(containerID)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            let changed = fetched.count != lines.count || fetched.last?.text != lines.last?.text
            lines = fetched
            error = nil
            if changed {
                scrollVersion += 1
            }
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        loaded = true
    }
}
