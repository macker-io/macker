import AppKit
import MackerTransport
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: DesktopModel
    @Environment(\.openSettings) private var openSettings
    @State private var imageDeletion: ImageDeletion?
    @State private var containerDeletion: ContainerDeletion?
    @State private var networkDeletion: ResourceRow?
    @State private var volumeDeletion: ResourceRow?
    @State private var volumeToClone: ResourceRow?
    @State private var containerDetailTab = ContainerDetailTab.info
    @State private var volumeDetailTab = VolumeDetailTab.info

    private enum VolumeDetailTab: String, CaseIterable {
        case info = "Info"
        case files = "Files"
    }

    var body: some View {
        layout
            // Let NavigationSplitView derive minimum window width from visible columns;
            // an outer minWidth breaks sidebar expand animations when winW < minWidth + sidebarWidth.
            .frame(minHeight: 400)
            .sheet(item: resourceDialog, content: dialogContent)
    }

    private enum ResourceDialog: Identifiable {
        case deleteImage(ImageDeletion)
        case deleteContainer(ContainerDeletion)
        case deleteNetwork(ResourceRow)
        case deleteVolume(ResourceRow)
        case cloneVolume(ResourceRow)

        var id: String {
            switch self {
            case .deleteImage(let item): "image:\(item.reference)"
            case .deleteContainer(let item): "container:\(item.id)"
            case .deleteNetwork(let row): "network:\(row.id)"
            case .deleteVolume(let row): "volume:\(row.id)"
            case .cloneVolume(let row): "clone:\(row.id)"
            }
        }
    }

    private var resourceDialog: Binding<ResourceDialog?> {
        Binding {
            if let imageDeletion { return .deleteImage(imageDeletion) }
            if let containerDeletion { return .deleteContainer(containerDeletion) }
            if let networkDeletion { return .deleteNetwork(networkDeletion) }
            if let volumeDeletion { return .deleteVolume(volumeDeletion) }
            if let volumeToClone { return .cloneVolume(volumeToClone) }
            return nil
        } set: { value in
            guard value == nil else { return }
            imageDeletion = nil
            containerDeletion = nil
            networkDeletion = nil
            volumeDeletion = nil
            volumeToClone = nil
        }
    }

    @ViewBuilder private func dialogContent(_ dialog: ResourceDialog) -> some View {
        switch dialog {
        case .deleteImage(let item):
            let reference = ImageReferenceDisplay.shortened(item.reference)
            let message = if item.isTag {
                "Remove the tag “\(reference)” from this image."
            } else if item.platforms.count > 1 {
                "Deleting “\(reference)” removes all of its local platform variants: \(item.platforms.joined(separator: ", "))."
            } else {
                "“\(reference)” will be removed from the local image store."
            }
            deleteDialog(
                title: item.isTag ? "Remove Image Tag?" : "Delete Image?",
                message: message,
                action: item.isTag ? "Remove Tag" : "Delete"
            ) {
                model.performImageOperation(.delete(item.reference))
            }
        case .deleteContainer(let item):
            deleteDialog(
                title: "Delete Container?",
                message: item.isRunning
                    ? "“\(item.name)” is running and will be stopped first. Its writable layer will be permanently removed."
                    : "“\(item.name)” and its writable layer will be permanently removed."
            ) {
                model.performContainerOperation(.delete(force: item.isRunning), container: item.id)
            }
        case .deleteNetwork(let row):
            deleteDialog(title: "Delete Network?", message: "“\(row.name)” will be permanently removed.") {
                model.deleteNetwork(row.id)
            }
        case .deleteVolume(let row):
            deleteDialog(title: "Delete Volume?", message: "“\(row.name)” and its data will be permanently removed.") {
                model.deleteVolume(row.id)
            }
        case .cloneVolume(let row):
            CreateVolumeSheet(model: model, cloneSource: row)
        }
    }

    private func deleteDialog(
        title: String, message: String, action: String = "Delete", confirm: @escaping () -> Void
    ) -> some View {
        AppDialog(
            title: title, symbol: "trash", primaryTitle: action, message: message,
            tone: .destructive, canConfirm: model.canModifyResources, onConfirm: confirm
        ) { EmptyView() }
    }

    @ViewBuilder private var layout: some View {
        if let kind = model.selection, !kind.isKubernetes {
            NavigationSplitView {
                sidebar
            } content: {
                dockerList(kind)
                    .id(kind)
                    .navigationTitle(kind.title)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationSplitViewColumnWidth(min: 400, ideal: 490)
            } detail: {
                dedicatedDetails(for: kind)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationSplitViewColumnWidth(min: kind == .containers ? 320 : 240, ideal: kind == .containers ? 420 : 280)
            }
            .navigationSplitViewStyle(.balanced)
            .toolbar(removing: .title)
        } else {
            NavigationSplitView {
                sidebar
            } detail: {
                Group {
                    if let kind = model.selection {
                        kubernetesDetail(kind)
                            .id(kind)
                            .navigationTitle(kind.title)
                    } else {
                        ContentUnavailableView("Choose a Resource", systemImage: "sidebar.left")
                    }
                }
                .navigationSplitViewColumnWidth(min: 510, ideal: 775)
            }
        }
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            ForEach(ResourceSection.allCases) { section in
                Section(section.title) {
                    ForEach(section.kinds) { kind in
                        Label(kind.title, systemImage: kind.symbol)
                            .tag(kind)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle("Macker")
        .navigationSplitViewColumnWidth(min: 150, ideal: 175)
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 8) {
                Label(model.connection.title, systemImage: model.connection.symbol)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("Settings…", systemImage: "gearshape") { openSettings() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Open Settings")
            }
            .padding(12)
        }
    }

    private var sidebarSelection: Binding<ResourceKind?> {
        Binding(get: { model.selection }, set: { kind in
            guard kind != model.selection else { return }
            model.selection = kind
            model.selectedResourceID = nil
            model.search = ""
        })
    }

    private func kubernetesDetail(_ kind: ResourceKind) -> some View {
        VStack(spacing: 0) {
            KubernetesMainPane(model: model, kind: kind)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: "\(kind.id)-\(model.connection.isConnected)-\(model.refreshEpoch)") {
            model.loadKubernetesStatus()
        }
    }

    private func selectedResource(for kind: ResourceKind) -> ResourceRow? {
        model.resources[kind]?.first { $0.id == model.selectedResourceID && $0.matches(model.search) }
    }

    /// Reload hostname when the selection changes or the container starts or stops.
    private var selectedResourceTaskID: String {
        let id = model.selectedResourceID ?? ""
        let status = model.resources[.containers]?.first { $0.id == id }?.tertiary ?? ""
        return "\(id)-\(status)"
    }

    private func dedicatedDetails(for kind: ResourceKind) -> some View {
        let image = kind == .images ? model.images.first { $0.id == model.selectedResourceID && $0.matches(model.search) } : nil
        let selected = kind == .images ? nil : selectedResource(for: kind)
        let row = kind == .containers ? selected?.insertingHostname(model.containerHostnameID == selected?.id ? model.containerHostname : nil) : selected
        let listIsEmpty = model.hasSnapshot && (kind == .images ? model.images.isEmpty : (model.resources[kind] ?? []).isEmpty)
        let showsContainerTabs = kind == .containers && row != nil
        let showsVolumeTabs = kind == .volumes && row != nil

        return Group {
            if let image {
                ImageInspector(model: model, image: image)
                    .id(image.id)
            } else if showsContainerTabs, let row {
                containerDetail(row)
            } else if showsVolumeTabs, volumeDetailTab == .files, let row {
                VolumeFilesView(model: model, row: row)
                    .id(row.id)
            } else if listIsEmpty {
                // The list column already explains the empty state.
                Color.clear
            } else {
                ResourceInspector(row: row)
            }
        }
            .task(id: kind == .containers ? selectedResourceTaskID : nil) {
                guard kind == .containers, let id = model.selectedResourceID,
                      model.resources[.containers]?.first(where: { $0.id == id })?.isRunning == true else { return }
                await model.loadContainerHostname(id)
            }
            .toolbar {
                detailLeadingToolbarItem(showsContainerTabs: showsContainerTabs, showsVolumeTabs: showsVolumeTabs)
                if hasDetailAction(kind: kind, image: image, row: row, showsVolumeTabs: showsVolumeTabs) || showsContainerTabs || showsVolumeTabs {
                    ToolbarSpacer(.flexible, placement: .primaryAction)
                }
                if hasDetailAction(kind: kind, image: image, row: row, showsVolumeTabs: showsVolumeTabs) {
                    ToolbarItem(placement: .primaryAction) {
                        detailActionMenu(kind: kind, image: image, row: row, showsVolumeTabs: showsVolumeTabs)
                    }
                }
            }
    }

    private func hasDetailAction(
        kind: ResourceKind,
        image: ImageRow?,
        row: ResourceRow?,
        showsVolumeTabs: Bool
    ) -> Bool {
        image != nil || (kind == .containers && row != nil) || (kind == .networks && row != nil) || (showsVolumeTabs && row != nil)
    }

    @ToolbarContentBuilder
    private func detailLeadingToolbarItem(showsContainerTabs: Bool, showsVolumeTabs: Bool) -> some ToolbarContent {
        if showsContainerTabs {
            ToolbarItem(placement: .primaryAction) {
                detailPicker(ContainerDetailTab.allCases, selection: $containerDetailTab)
            }
        } else if showsVolumeTabs {
            ToolbarItem(placement: .primaryAction) {
                detailPicker(VolumeDetailTab.allCases, selection: $volumeDetailTab)
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                Text("Details")
                    .font(.headline)
                    .padding(.leading, 10)
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    @ViewBuilder
    private func detailActionMenu(
        kind: ResourceKind,
        image: ImageRow?,
        row: ResourceRow?,
        showsVolumeTabs: Bool
    ) -> some View {
        if let image {
            Menu("Image Actions", systemImage: "ellipsis.circle") {
                ImageResourceActions(image: image, model: model, deletion: $imageDeletion)
            }
            .help("Actions for the selected image")
        } else if kind == .containers, let row {
            Menu("Container Actions", systemImage: "ellipsis.circle") {
                ContainerResourceActions(row: row, model: model, deletion: $containerDeletion)
            }
            .help("Actions for the selected container")
        } else if kind == .networks, let row {
            networkActionsMenu(for: row)
        } else if showsVolumeTabs, let row {
            volumeActionsMenu(for: row)
        }
    }

    private func networkActionsMenu(for row: ResourceRow) -> some View {
        Menu("Network Actions", systemImage: "ellipsis.circle") {
            Button("Copy Name") { copyResourceValue(row.name) }
            Button("Copy Network ID") { copyResourceValue(row.id) }
            Divider()
            Button("Delete…", role: .destructive) { networkDeletion = row }
                .disabled(!model.canModifyResources || row.isBuiltInNetwork)
        }
        .help("Actions for the selected network")
    }

    private func volumeActionsMenu(for row: ResourceRow) -> some View {
        let inUse = row.volumeInfo?.isInUse != false
        let disabled = !model.canModifyResources || inUse
        return Menu("Volume Actions", systemImage: "ellipsis.circle") {
            Button("Copy Name") { copyResourceValue(row.name) }
            Button("Copy Mount Point") { copyResourceValue(row.tertiary) }
            Divider()
            Button("Export…") { exportVolume(row) }
                .disabled(disabled)
            Button("Clone…") { volumeToClone = row }
                .disabled(disabled)
            Divider()
            Button("Delete…", role: .destructive) { volumeDeletion = row }
                .disabled(disabled)
        }
        .help("Actions for the selected volume")
    }

    private func detailPicker<Tab: Hashable & RawRepresentable>(
        _ tabs: [Tab], selection: Binding<Tab>
    ) -> some View where Tab.RawValue == String {
        Menu {
            Picker("Details View", selection: selection) {
                ForEach(tabs, id: \.self) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    ForEach(tabs, id: \.self) { tab in Text(tab.rawValue).hidden() }
                    Text(selection.wrappedValue.rawValue)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
            }
        }
        .menuIndicator(.hidden)
        .help("Details View")
        .accessibilityLabel("Details View")
        .fixedSize()
    }

    private func exportVolume(_ row: ResourceRow) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gzip]
        panel.nameFieldStringValue = "\(row.name).tar.gz"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        model.exportVolume(row.id, to: destination)
    }

    private func copyResourceValue(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @ViewBuilder private func containerDetail(_ row: ResourceRow) -> some View {
        switch containerDetailTab {
        case .info:
            ResourceInspector(row: row)
        case .stats:
            ContainerStatsView(model: model, row: row)
                .id(row.id)
        case .logs:
            ContainerLogsView(model: model, containerID: row.id)
                .id(row.id)
        case .terminal:
            ContainerTerminalView(model: model, row: row)
                .id(row.id)
        case .files:
            ContainerFilesView(model: model, row: row)
                .id(row.id)
        }
    }

    private func dockerList(_ kind: ResourceKind) -> some View {
        let filtered = (model.resources[kind] ?? []).filter { $0.matches(model.search) }
        let list = VStack(spacing: 0) {
            if case .disconnected = model.connection, model.hasSnapshot {
                Label("Offline — showing the last loaded resources.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Divider()
            } else if case .degraded = model.connection, model.hasSnapshot {
                Label("Refresh failed — showing the last loaded resources.", systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                Divider()
            }
            Group {
                if case .disconnected(let reason) = model.connection, !model.hasSnapshot {
                    offlineView(reason)
                } else if case .degraded = model.connection, !model.hasSnapshot {
                    ContentUnavailableView {
                        Label("Resources Unavailable", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text("Macker answered /version, but listing containers and images failed. Try Refresh; Network, Storage, and Kubernetes in Settings load on their own.")
                    } actions: {
                        Button("Try Again") { model.refresh() }
                            .disabled(model.isRefreshing)
                    }
                } else if !model.hasSnapshot {
                    ProgressView("Connecting to Macker…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    if kind == .images {
                        ImagesView(model: model, deletion: $imageDeletion)
                    } else {
                        ResourceList(
                            kind: kind, rows: filtered, model: model, search: $model.search,
                            selection: $model.selectedResourceID, containerDeletion: $containerDeletion,
                            networkDeletion: $networkDeletion, volumeDeletion: $volumeDeletion,
                            showLogs: { containerDetailTab = .logs }
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        return Group {
            if !model.hasSnapshot {
                list.modifier(ResourceHeader(kind: kind, search: $model.search) { EmptyView() })
            } else {
                list
            }
        }
        .overlay(alignment: .bottom) {
            ResourceStatusToast(model: model)
        }
        .animation(.snappy(duration: 0.22), value: model.resourceStatusMessage)
    }

    private func offlineView(_ reason: String) -> some View {
        ContentUnavailableView {
            Label("Macker is Offline", systemImage: "shippingbox")
        } description: {
            VStack(spacing: 8) {
                Text("Start mackerd to manage local resources, then try again.")
                Text(reason)
                Text(model.socketPath)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        } actions: {
            Button(model.canStartBundledDaemon ? "Start Macker" : "Try Again") {
                if model.canStartBundledDaemon {
                    model.startBundledDaemonAndRefresh()
                } else {
                    model.refresh()
                }
            }
            .disabled(model.isRefreshing)
        }
    }
}

/// Floating status card at the bottom of the middle column (image ops / failures).
private struct ResourceStatusToast: View {
    @Bindable var model: DesktopModel

    var body: some View {
        if let message = model.resourceStatusMessage {
            HStack(spacing: 10) {
                statusLeading
                Text(message)
                    .font(.callout)
                    .foregroundStyle(model.resourceStatusIsFailure ? Color.primary : Color.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    model.dismissResourceStatus()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(message)
        }
    }

    @ViewBuilder private var statusLeading: some View {
        if model.resourceStatusIsFailure {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.body)
        } else if let fraction = model.resourceProgress?.fraction {
            ProgressView(value: fraction)
                .frame(width: 72)
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }
}

private struct KubernetesMainPane: View {
    @Bindable var model: DesktopModel
    let kind: ResourceKind

    var body: some View {
        switch model.kubernetesPhase {
        case .offline:
            ContentUnavailableView {
                Label("Macker is Offline", systemImage: "shippingbox")
            } description: {
                Text("Connect to Macker to manage Kubernetes.")
            } actions: {
                Button(model.canStartBundledDaemon ? "Start Macker" : "Try Again") {
                    if model.canStartBundledDaemon {
                        model.startBundledDaemonAndRefresh()
                    } else {
                        model.refresh()
                    }
                }
                .disabled(model.isRefreshing)
            }
        case .loading:
            ProgressView("Loading Kubernetes status…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unknown(let message):
            ContentUnavailableView {
                Label("Kubernetes Status Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.loadKubernetesStatus() }
                    .disabled(model.kubernetesMutating)
            }
        case .disabled:
            enableKubernetesPlaceholder
        case .transitioning(let status):
            VStack(spacing: 16) {
                ProgressView()
                Text(transitionTitle(status.state))
                    .font(.headline)
                if let detail = status.detail, !detail.isEmpty {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                kubernetesEnableToggle
                experimentalTip
                if let error = model.kubernetesActionError {
                    Text(error)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        case .ready(let status):
            VStack(spacing: 16) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text("Kubernetes is ready")
                    .font(.title2.weight(.semibold))
                Text("\(kind.title) resource lists are not connected in this build yet.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let endpoint = status.endpoint {
                    Text(endpoint)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                }
                kubernetesEnableToggle
                if let error = model.kubernetesActionError {
                    Text(error)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        }
    }

    private var enableKubernetesPlaceholder: some View {
        VStack(spacing: 16) {
            kubernetesEnableToggle
            experimentalTip
            if let error = model.kubernetesActionError {
                Text(error)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var kubernetesEnableToggle: some View {
        Toggle(isOn: Binding(
            get: { model.isKubernetesEnabled },
            set: { model.setKubernetesEnabled($0) }
        )) {
            Text("Enable Kubernetes")
        }
        .toggleStyle(.switch)
        .disabled(!model.canChangeKubernetes)
        .fixedSize()
    }

    private var experimentalTip: some View {
        Text("Single-node K3s requires the dedicated K3s kernel; the first start may download the K3s image.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)
    }

    private func transitionTitle(_ state: String) -> String {
        switch state {
        case "busy": return model.kubernetesMutating ? "Updating Kubernetes…" : "Kubernetes is busy…"
        case "initializing": return "Kubernetes is starting…"
        default: return "Kubernetes is changing…"
        }
    }
}

struct ResourceHeader<Actions: View>: ViewModifier {
    let kind: ResourceKind
    var subtitle: Text? = nil
    @Binding var search: String
    @ViewBuilder var actions: () -> Actions

    func body(content: Content) -> some View {
        content
            .navigationSubtitle(subtitle ?? Text(""))
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    ResourceToolbarTitle(title: Text(kind.title), subtitle: subtitle)
                }
                .sharedBackgroundVisibility(.hidden)

                ToolbarSpacer(.flexible, placement: .primaryAction)
                ToolbarItemGroup(placement: .primaryAction) { actions() }
                if kind == .volumes {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    ResourceSearchControl(text: $search, accessibilityLabel: "Search \(kind.title)")
                        .id(kind)
                }
            }
    }
}

private struct ResourceToolbarTitle: View {
    let title: Text
    var subtitle: Text? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            title.font(.headline)
            if let subtitle {
                subtitle.font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.leading, 10)
    }
}

private struct ResourceSearchControl: View {
    @Binding var text: String
    let accessibilityLabel: String
    @State private var expanded = false

    var body: some View {
        if expanded || !text.isEmpty {
            ResourceSearchField(text: $text, accessibilityLabel: accessibilityLabel, focusOnAttach: expanded) {
                if text.isEmpty { expanded = false }
            } onCancel: {
                text = ""
                expanded = false
            }
            .frame(width: 150)
        } else {
            Button(accessibilityLabel, systemImage: "magnifyingglass") { expanded = true }
                .labelStyle(.iconOnly)
                .help(accessibilityLabel)
                .keyboardShortcut("f", modifiers: .command)
        }
    }
}

private struct ResourceSearchField: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabel: String
    let focusOnAttach: Bool
    let onEndEditing: () -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NSSearchField {
        let field = SearchField()
        field.focusOnAttach = focusOnAttach
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        context.coordinator.onEndEditing = onEndEditing
        context.coordinator.onCancel = onCancel
        field.placeholderString = String(localized: "Search")
        field.setAccessibilityLabel(accessibilityLabel)
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    private final class SearchField: NSSearchField {
        var focusOnAttach = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard focusOnAttach, window != nil else { return }
            focusOnAttach = false
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var onEndEditing: () -> Void = {}
        var onCancel: () -> Void = {}

        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSSearchField {
                text.wrappedValue = field.stringValue
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in self?.onEndEditing() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            onCancel()
            return true
        }
    }
}

private struct ResourceList: View {
    let kind: ResourceKind
    let rows: [ResourceRow]
    let model: DesktopModel
    @Binding var search: String
    @Binding var selection: String?
    @Binding var containerDeletion: ContainerDeletion?
    @Binding var networkDeletion: ResourceRow?
    @Binding var volumeDeletion: ResourceRow?
    let showLogs: () -> Void

    static let sampleCommand = "macker run -d --name web -p 8080:80 nginx"

    private enum SortKey: String, Identifiable {
        case name, secondary, tertiary, created, size
        var id: Self { self }

        func title(for kind: ResourceKind) -> String {
            switch self {
            case .name: kind.columnTitle
            case .secondary: kind.secondColumn
            case .tertiary: kind.thirdColumn
            case .created: "Created"
            case .size: "Size"
            }
        }

        func precedes(_ lhs: ResourceRow, _ rhs: ResourceRow) -> Bool {
            let comparison: ComparisonResult
            switch self {
            case .name: comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .secondary: comparison = lhs.secondary.localizedStandardCompare(rhs.secondary)
            case .tertiary: comparison = lhs.tertiary.localizedStandardCompare(rhs.tertiary)
            case .created: comparison = compare(lhs.volumeInfo?.created, rhs.volumeInfo?.created)
            case .size: comparison = compare(lhs.volumeInfo?.size, rhs.volumeInfo?.size)
            }
            if comparison != .orderedSame { return comparison == .orderedAscending }
            if self != .name {
                let nameComparison = lhs.name.localizedStandardCompare(rhs.name)
                if nameComparison != .orderedSame { return nameComparison == .orderedAscending }
            }
            return lhs.id < rhs.id
        }

        private func compare<Value: Comparable>(_ lhs: Value?, _ rhs: Value?) -> ComparisonResult {
            if lhs == rhs { return .orderedSame }
            guard let lhs else { return .orderedDescending }
            guard let rhs else { return .orderedAscending }
            return lhs < rhs ? .orderedAscending : .orderedDescending
        }
    }

    @State private var sort = SortKey.name
    @State private var collapsedGroups: Set<String> = []
    @State private var showingCreateVolume = false
    @State private var showingCreateContainer = false

    private var sortedRows: [ResourceRow] {
        rows.sorted(by: sort.precedes)
    }

    var body: some View {
        let rows = sortedRows
        list(rows)
            .modifier(ResourceHeader(
                kind: kind, subtitle: Text(countLabel), search: $search
            ) {
                if kind == .containers {
                    Button("New Container", systemImage: "plus") { showingCreateContainer = true }
                        .labelStyle(.iconOnly)
                        .disabled(!model.canModifyResources)
                        .help("New Container")
                } else if kind == .volumes {
                    Button("Add Volume", systemImage: "plus") { showingCreateVolume = true }
                        .labelStyle(.iconOnly)
                        .disabled(!model.canModifyResources)
                        .help("Add Volume")
                }
                Menu {
                    Picker("Sort By", selection: $sort) {
                        ForEach(kind == .volumes ? [SortKey.name, .created, .size] : [.name, .secondary, .tertiary]) { key in
                            Text(key.title(for: kind)).tag(key)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .help("Sort \(kind.title.lowercased())")
            })
            .sheet(isPresented: $showingCreateVolume) { CreateVolumeSheet(model: model) }
            .sheet(isPresented: $showingCreateContainer) { CreateContainerSheet(model: model) }
            .onChange(of: rows.map(\.id)) { _, ids in
                if let selected = selection, !ids.contains(selected) {
                    selection = nil
                }
            }
    }

    private var countLabel: String {
        let count = rows.count
        switch kind {
        case .containers: return count == 1 ? "1 container" : "\(count) containers"
        case .builds: return count == 0 ? "History not available" : count == 1 ? "1 build" : "\(count) builds"
        case .networks: return count == 1 ? "1 network" : "\(count) networks"
        case .volumes: return count == 1 ? "1 volume" : "\(count) volumes"
        default: return "\(count) \(kind.title.lowercased())"
        }
    }

    private func list(_ rows: [ResourceRow]) -> some View {
        let groups = kind == .containers ? Set(rows.compactMap(\.group)).sorted { $0.localizedStandardCompare($1) == .orderedAscending } : []
        return List(selection: $selection) {
            if groups.isEmpty {
                ForEach(rows) { rowView($0) }
            } else {
                ForEach(groups, id: \.self) { project in
                    let members = rows.filter { $0.group == project }
                    Section(isExpanded: expansion(for: project)) {
                        ForEach(members) { rowView($0) }
                    } header: {
                        groupHeader(project, members: members)
                    }
                }
                let standalone = rows.filter { $0.group == nil }
                if !standalone.isEmpty {
                    Section("Standalone") {
                        ForEach(standalone) { rowView($0) }
                    }
                }
            }
        }
        .listStyle(.inset)
        // Live inserts can keep the list's one-line estimate instead of measuring the Volume row.
        .transformEnvironment(\.defaultMinListRowHeight) { height in
            if kind == .volumes { height = max(height, 51) }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            if kind == .containers, let id = ids.first, let row = rows.first(where: { $0.id == id }) {
                ContainerResourceActions(row: row, model: model, deletion: $containerDeletion) {
                    selection = row.id
                    showLogs()
                }
            }
        }
        .onDeleteCommand {
            guard kind == .containers, model.canModifyResources,
                  let row = rows.first(where: { $0.id == selection }) else { return }
            containerDeletion = ContainerDeletion(id: row.id, name: row.name, isRunning: row.isRunning)
        }
        .overlay {
            if rows.isEmpty {
                emptyState
            }
        }
    }

    private func rowView(_ row: ResourceRow) -> some View {
        ResourceListRow(
            icon: Image(systemName: row.listSymbol ?? kind.symbol)
                .font(.system(size: 18))
                .foregroundStyle(row.isRunning ? Color.accentColor : Color.secondary),
            title: Text(verbatim: row.name).fontWeight(.medium),
            subtitle: row.subtitle
        ) {
            if kind == .containers {
                ContainerRowActions(row: row, model: model, deletion: $containerDeletion)
            } else if kind == .networks {
                resourceRowIconButton(
                    "trash", help: row.isBuiltInNetwork ? "Built-in networks cannot be deleted" : "Delete",
                    label: "Delete \(row.name)", enabled: model.canModifyResources && !row.isBuiltInNetwork
                ) { networkDeletion = row }
            } else if let volume = row.volumeInfo {
                resourceRowIconButton(
                    "trash", help: volume.isInUse ? "Volume is referenced by a container" : "Delete",
                    label: "Delete \(row.name)", enabled: model.canModifyResources && !volume.isInUse
                ) { volumeDeletion = row }
            }
        }
        .accessibilityValue(row.trailingStatus ?? "")
        .tag(row.id)
    }

    private func groupHeader(_ project: String, members: [ResourceRow]) -> some View {
        let running = members.filter(\.isRunning).count
        return HStack(spacing: 6) {
            Label(project, systemImage: "square.stack.3d.up")
            Spacer()
            Text("\(running)/\(members.count) running")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .help("Compose project \(project)")
    }

    private func expansion(for project: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedGroups.contains(project) },
            set: { expanded in
                if expanded { collapsedGroups.remove(project) } else { collapsedGroups.insert(project) }
            }
        )
    }

    @ViewBuilder private var emptyState: some View {
        if !search.isEmpty {
            ContentUnavailableView.search
        } else if kind == .containers {
            ContentUnavailableView {
                Label("No Containers", systemImage: kind.symbol)
            } description: {
                VStack(spacing: 8) {
                    Text("Create a container here or run this command in Terminal:")
                    Text(verbatim: Self.sampleCommand)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
            } actions: {
                Button("New Container") { showingCreateContainer = true }
                    .disabled(!model.canModifyResources)
                Button("Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.sampleCommand, forType: .string)
                }
            }
        } else if kind == .builds {
            ContentUnavailableView {
                Label("Build History Not Available", systemImage: kind.symbol)
            } description: {
                Text(model.isBuilding
                    ? "A build is running now. This version of Macker doesn't list build history yet."
                    : "This version of Macker doesn't list build history yet. docker build and docker compose build still work normally.")
            }
        } else {
            ContentUnavailableView("No \(kind.title)", systemImage: kind.symbol)
        }
    }
}

private struct ImageInspector: View {
    let model: DesktopModel
    let image: ImageRow

    @State private var selectedPlatform: String?
    @State private var inspection: DesktopDaemonClient.ImageInspection?
    @State private var inspectedPlatform: String?
    @State private var loadFailed = false

    private var platform: String? {
        if let selectedPlatform, image.platforms.contains(selectedPlatform) { return selectedPlatform }
        return image.platforms.first ?? image.platform
    }

    private var platformSelection: Binding<String> {
        Binding(get: { platform ?? "" }, set: { selectedPlatform = $0 })
    }

    var body: some View {
        let connected = model.connection.isConnected
        let selected = platform
        let loaded = inspectedPlatform == selected ? inspection : nil
        let details = loaded?.Config.inspectorDetails ?? [ResourceRow.Detail(
            label: "Status", value: !connected || loadFailed ? "Unavailable" : "Loading…"
        )]
        let created = loaded?.Created.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
        ResourceInspector(
            row: image.inspectorRow(configuration: details, selectedPlatform: selected, variantCreated: created),
            imagePlatforms: image.platforms,
            imagePlatformSelection: image.platforms.count > 1 ? platformSelection : nil
        )
        .task(id: "\(connected)-\(selected ?? "")-\(image.platforms.count)") {
            guard connected else { return }
            loadFailed = false
            do {
                let result = try await model.fetchImageInspection(image.id, platform: image.platforms.count > 1 ? selected : nil)
                guard !Task.isCancelled else { return }
                inspectedPlatform = selected
                inspection = result
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
            }
        }
    }
}

private struct ResourceInspector: View {
    let row: ResourceRow?
    var imagePlatforms: [String] = []
    var imagePlatformSelection: Binding<String>? = nil

    var body: some View {
        if let row {
            Form {
                ForEach(row.detailSections) { section in
                    Section {
                        if section.title == "Port Forwards" {
                            PortForwardsTable(ports: row.ports, isRunning: row.isRunning)
                        } else {
                            ForEach(section.details) { detail in
                                if detail.label == "Platform", let imagePlatformSelection {
                                    Picker("Platform", selection: imagePlatformSelection) {
                                        ForEach(imagePlatforms, id: \.self) { Text(verbatim: $0).tag($0) }
                                    }
                                    .pickerStyle(.menu)
                                } else {
                                    LabeledContent(detail.label) {
                                        CopyableValue(value: detail.value, label: detail.label, clipboardValue: detail.clipboardValue)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        if !section.title.isEmpty {
                            Text(section.title)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        } else {
            ScrollView {
                ContentUnavailableView {
                    Label("No Selection", systemImage: "sidebar.right")
                } description: {
                    Text("Select a resource to view its details.")
                }
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center, for: .alignment)
        }
    }
}

/// Host Port / Container Port / Protocol, matching the usual Docker publish columns.
private struct PortForwardsTable: View {
    let ports: [ResourceRow.PublishedPort]
    let isRunning: Bool

    var body: some View {
        if ports.isEmpty {
            Text("None")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    columnHeader("Host Port")
                    columnHeader("Container Port")
                    columnHeader("Protocol")
                }

                ForEach(ports) { port in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        hostPort(port)
                        columnValue(String(port.containerPort), label: "Container Port")
                        columnValue(port.proto.uppercased(), label: "Protocol")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func columnHeader(_ title: String) -> some View {
        Text(title)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func columnValue(_ value: String, label: String) -> some View {
        CopyableValue(value: value, label: label, alignment: .leading)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func hostPort(_ port: ResourceRow.PublishedPort) -> some View {
        let label = hostPortLabel(port)
        Group {
            if isRunning, let url = port.browseURL {
                Link(label, destination: url)
            } else {
                CopyableValue(value: label, label: "Host Port", alignment: .leading)
                    .foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func hostPortLabel(_ port: ResourceRow.PublishedPort) -> String {
        let ip = port.hostIP
        if ip.isEmpty || ip == "0.0.0.0" || ip == "::" {
            return String(port.hostPort)
        }
        return ip.contains(":") ? "[\(ip)]:\(port.hostPort)" : "\(ip):\(port.hostPort)"
    }
}
