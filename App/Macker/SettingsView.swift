import AppKit
import SwiftUI
import Virtualization

struct SettingsView: View {
    @Bindable var model: DesktopModel
    @AppStorage("settingsPane") private var pane = Pane.general

    private enum Pane: String {
        case general, system, network, storage, docker, kubernetes
    }

    var body: some View {
        TabView(selection: $pane) {
            GeneralSettingsPane(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag(Pane.general)
            SystemSettingsPane(model: model)
                .tabItem { Label("System", systemImage: "cpu") }
                .tag(Pane.system)
            NetworkSettingsPane(model: model)
                .tabItem { Label("Network", systemImage: "network") }
                .tag(Pane.network)
            StorageSettingsPane(model: model)
                .tabItem { Label("Storage", systemImage: "internaldrive") }
                .tag(Pane.storage)
            DockerSettingsPane(model: model)
                .tabItem { Label("Docker", systemImage: "shippingbox") }
                .tag(Pane.docker)
            KubernetesSettingsPane(model: model)
                .tabItem { Label("Kubernetes", systemImage: "helm") }
                .tag(Pane.kubernetes)
        }
        // Wide enough for all six native top tabs without clipping.
        .frame(width: 640, height: 360)
    }
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @Bindable var model: DesktopModel
    @AppStorage(DesktopPreferences.showContainerNamesKey) private var showContainerNames = true
    @AppStorage(DesktopPreferences.terminalFontSizeKey) private var terminalFontSize = DesktopPreferences.defaultTerminalFontSize
    @State private var openAtLogin = DesktopPreferences.LoginItem.isEnabled
    @State private var loginError: String?
    @State private var loginDetail = DesktopPreferences.LoginItem.statusDetail

    var body: some View {
        Form {
            Section {
                Toggle(
                    "Show in Menu Bar",
                    isOn: Binding(
                        get: { model.showInMenuBar },
                        set: { model.setShowInMenuBar($0) }
                    )
                )
                Toggle("Show Container Names", isOn: $showContainerNames)
                    .disabled(!model.showInMenuBar)
            } header: {
                Text("Menu Bar")
            } footer: {
                Text("The menu bar shows the running container count even when names are hidden. Restore a hidden menu bar icon from the Macker menu.")
            }

            Section {
                Toggle("Open at Login", isOn: Binding(
                    get: { openAtLogin },
                    set: { setOpenAtLogin($0) }
                ))
                if let loginDetail {
                    Text(loginDetail)
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                if let loginError {
                    Text(loginError)
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            } header: {
                Text("Login")
            } footer: {
                Text("Open Macker automatically when you sign in to this Mac.")
            }

            Section("Terminal") {
                Stepper(value: $terminalFontSize, in: DesktopPreferences.terminalFontSizeRange) {
                    LabeledContent("Font Size", value: "\(terminalFontSize) pt")
                }
                .accessibilityLabel("Terminal Font Size")
                .accessibilityValue("\(terminalFontSize) points")
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { refreshLoginState() }
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        loginError = nil
        do {
            try DesktopPreferences.LoginItem.setEnabled(enabled)
            refreshLoginState()
        } catch {
            loginError = error.localizedDescription
            refreshLoginState()
        }
    }

    private func refreshLoginState() {
        openAtLogin = DesktopPreferences.LoginItem.isEnabled
        loginDetail = DesktopPreferences.LoginItem.statusDetail
    }
}

// MARK: - System

private struct SystemSettingsPane: View {
    @Bindable var model: DesktopModel
    @State private var rosettaStatus = Self.localRosettaStatus()

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    Label(model.connection.title, systemImage: model.connection.symbol)
                }
                LabeledContent("Version") {
                    Text(model.daemonVersion ?? "—")
                        .foregroundStyle(model.daemonVersion == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                }
                if case .disconnected = model.connection {
                    LabeledContent("Detail") {
                        Text("Could not reach Macker. Check the socket path and daemon status.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                } else if case .degraded = model.connection {
                    LabeledContent("Detail") {
                        Text("Daemon responded to /version, but the resource list failed. Settings data pages can still load independently.")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }

            Section {
                LabeledContent("Native Container Platform", value: model.daemonPlatform ?? "Unavailable")
                LabeledContent("Linux Rosetta on This Mac", value: rosettaStatus)
            } header: {
                Text("Runtime")
            } footer: {
                Text("Running linux/amd64 containers on Apple silicon requires Linux Rosetta. Set vCPU count and memory when creating a container.")
            }

            Section {
                HStack {
                    Spacer()
                    if model.isRechecking {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 8)
                    }
                    Button("Recheck Connection") {
                        model.recheckConnection()
                        rosettaStatus = Self.localRosettaStatus()
                    }
                        .disabled(model.isRechecking)
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .onAppear { rosettaStatus = Self.localRosettaStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            rosettaStatus = Self.localRosettaStatus()
        }
    }

    private static func localRosettaStatus() -> String {
        #if arch(arm64)
        switch VZLinuxRosettaDirectoryShare.availability {
        case .installed: "Installed"
        case .notInstalled: "Not Installed"
        case .notSupported: "Not Supported"
        @unknown default: "Unavailable"
        }
        #else
        "Not Supported"
        #endif
    }
}

// MARK: - Network

private struct NetworkSettingsPane: View {
    @Bindable var model: DesktopModel
    @State private var hostProxy = DesktopDaemonClient.hostProxySummary()
    @State private var bridge: DesktopDaemonClient.ContainerNetworkSummary?
    @State private var draft = ""
    @State private var saving = false
    @State private var saveError: String?
    @State private var error: String?
    @State private var loading = false
    @State private var loadGeneration = 0

    var body: some View {
        Form {
            Section {
                LabeledContent("Mode") {
                    Text(hostProxy.mode.rawValue)
                        .foregroundStyle(hostProxy.mode == .unavailable ? .secondary : .primary)
                }
                LabeledContent("Enabled Protocols") {
                    Text(protocolsLabel(hostProxy.enabledProtocols))
                        .foregroundStyle(hostProxy.enabledProtocols.isEmpty ? .secondary : .primary)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Host Network")
            } footer: {
                Text("Shows the macOS proxy settings. To change them, use System Settings → Network. These settings are not applied to containers.")
            }

            Section {
                if !model.connection.isConnected {
                    Text("Connect to Macker to load the default bridge.")
                        .foregroundStyle(.secondary)
                } else if loading && bridge == nil {
                    ProgressView()
                        .controlSize(.small)
                } else if let error {
                    Text(error)
                        .foregroundStyle(.orange)
                } else if let bridge {
                    if !bridge.available {
                        Text("Default bridge network is unavailable.")
                            .foregroundStyle(.secondary)
                    } else {
                        LabeledContent("Active IPv4 Subnet") {
                            Text(bridge.subnet ?? "—")
                                .foregroundStyle(bridge.subnet == nil ? .secondary : .primary)
                                .textSelection(.enabled)
                        }
                        LabeledContent("Gateway") {
                            Text(bridge.gateway ?? "—")
                                .foregroundStyle(bridge.gateway == nil ? .secondary : .primary)
                                .textSelection(.enabled)
                        }
                        LabeledContent("IPv6") {
                            Text(ipv6Label(bridge))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                        if bridge.writable {
                            if let pending = bridge.pendingSubnet {
                                LabeledContent("Pending IPv4 Subnet", value: pending)
                                if let reason = bridge.pendingError {
                                    Text("Not applied: \(reason)").foregroundStyle(.orange)
                                }
                            }
                            let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            TextField("New IPv4 Subnet", text: $draft, prompt: Text("172.28.0.0/16"))
                                .disabled(loading || saving)
                            HStack {
                                Button("Save for Restart") {
                                    Task { await save(trimmedDraft) }
                                }
                                .disabled(loading || saving || trimmedDraft.isEmpty || trimmedDraft == bridge.subnet || trimmedDraft == bridge.pendingSubnet)
                                if bridge.pendingSubnet != nil {
                                    Button("Cancel Pending Change") { Task { await save(nil) } }
                                        .disabled(loading || saving)
                                }
                                if saving { ProgressView().controlSize(.small) }
                            }
                            if let saveError { Text(saveError).foregroundStyle(.orange) }
                        } else {
                            Text("Update the Macker daemon to edit the default bridge.")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Container Network")
            } footer: {
                Text("Saving does not restart Macker. A change requires an unused default bridge, including no stopped containers attached. New default bridge attachments wait until restart or cancellation. Other networks and the macOS proxy are not changed.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .task(id: settingsLoadToken) { await load() }
    }

    private var settingsLoadToken: String {
        "\(model.connection.isConnected)-\(model.refreshEpoch)"
    }

    private func protocolsLabel(_ protocols: [String]) -> String {
        protocols.isEmpty ? "None" : protocols.joined(separator: ", ")
    }

    private func ipv6Label(_ bridge: DesktopDaemonClient.ContainerNetworkSummary) -> String {
        guard bridge.ipv6Enabled else { return "Disabled" }
        let parts = [bridge.subnet6, bridge.gateway6].compactMap { $0 }
        return parts.isEmpty ? "Enabled" : parts.joined(separator: " · ")
    }

    private func save(_ subnet: String?) async {
        guard model.connection.isConnected, bridge?.writable == true, !loading, !saving else { return }
        saving = true
        saveError = nil
        let token = settingsLoadToken
        do {
            let result = try await model.saveDefaultBridgeSubnet(subnet)
            if token == settingsLoadToken {
                bridge = result
                draft = result.pendingSubnet ?? result.subnet ?? ""
            }
        } catch {
            if token == settingsLoadToken { saveError = error.localizedDescription }
        }
        saving = false
        if token != settingsLoadToken { await load() }
    }

    private func load() async {
        guard !saving else { return }
        loadGeneration += 1
        let generation = loadGeneration
        saveError = nil
        hostProxy = model.hostProxySummary()
        guard model.connection.isConnected else {
            guard generation == loadGeneration else { return }
            bridge = nil
            error = nil
            loading = false
            return
        }
        loading = true
        do {
            let result = try await model.fetchContainerNetworkSummary()
            guard generation == loadGeneration else { return }
            bridge = result
            draft = result.pendingSubnet ?? result.subnet ?? ""
            error = nil
            loading = false
        } catch {
            guard generation == loadGeneration else { return }
            bridge = nil
            self.error = error.localizedDescription
            loading = false
        }
    }
}

// MARK: - Storage

private struct StorageSettingsPane: View {
    @Bindable var model: DesktopModel
    @State private var summary: DesktopDaemonClient.StorageSummary?
    @State private var error: String?
    @State private var loading = false
    @State private var loadGeneration = 0

    var body: some View {
        Form {
            Section {
                if !model.connection.isConnected {
                    Text("Connect to Macker to load storage.")
                        .foregroundStyle(.secondary)
                } else if loading && summary == nil {
                    ProgressView()
                        .controlSize(.small)
                } else if let error {
                    Text(error)
                        .foregroundStyle(.orange)
                } else if let summary {
                    LabeledContent("Docker Root") {
                        if summary.dockerRootDir.hasPrefix("/") {
                            CopyableValue(value: summary.dockerRootDir, label: "Docker Root Path", singleLine: true)
                                .frame(maxWidth: 380, alignment: .trailing)
                        } else {
                            Text("Unavailable").foregroundStyle(.secondary)
                        }
                    }
                    if let total = summary.volumeTotalCapacity,
                       let available = summary.volumeAvailableCapacity,
                       total > 0 {
                        diskUsage(total: total, free: available, store: summary.storeAllocatedBytes)
                    } else {
                        LabeledContent("Capacity") {
                            Text("Unavailable")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if summary.requiresDaemonUpdate {
                        Text("Update the Macker daemon to view disk capacity.")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Disk")
            } footer: {
                Text("Usage is for the disk containing Docker Root. Macker data is estimated from allocated blocks; APFS clones may share space.")
            }

            Section {
                if let summary {
                    LabeledContent("Macker App") {
                        usageLabel(summary.appAllocatedBytes)
                    }
                    LabeledContent("Image Cache") {
                        usageLabel(summary.imageCacheAllocatedBytes)
                    }
                    LabeledContent("Local Image Content") {
                        Text(layersLabel(summary.layersSize))
                            .textSelection(.enabled)
                    }
                } else if model.connection.isConnected, loading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text("—")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Macker")
            } footer: {
                Text("Image Cache includes downloaded content and unpacked images under Docker Root. The app itself is measured separately.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .task(id: settingsLoadToken) { await load() }
    }

    private var settingsLoadToken: String {
        "\(model.connection.isConnected)-\(model.refreshEpoch)"
    }

    private func layersLabel(_ bytes: Int64?) -> String {
        guard let bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func usageLabel(_ bytes: Int64?) -> some View {
        Text(bytes.map(diskSize) ?? "Unavailable")
            .foregroundStyle(bytes == nil ? Color.secondary : Color.accentColor)
            .monospacedDigit()
    }

    private func diskSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func diskUsage(total: Int64, free: Int64, store: Int64?) -> some View {
        let available = max(0, min(free, total))
        let used = total - available
        let macker = max(0, min(store ?? 0, used))
        let other = used - macker
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent("Disk Usage", value: "\(diskSize(available)) free of \(diskSize(total))")
            GeometryReader { proxy in
                HStack(spacing: 0) {
                    Color.accentColor.frame(width: proxy.size.width * CGFloat(Double(macker) / Double(total)))
                    Color.secondary.opacity(0.75).frame(width: proxy.size.width * CGFloat(Double(other) / Double(total)))
                    Color.secondary.opacity(0.2)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 10)
            .accessibilityHidden(true)
            HStack(spacing: 16) {
                usageLegend("Macker Data & Cache", color: .accentColor, size: store)
                usageLegend(store == nil ? "Used Space" : "Other Used Space", color: .secondary.opacity(0.75), size: other)
                usageLegend("Free", color: .secondary.opacity(0.2), size: available)
            }
            .font(.caption)
        }
    }

    private func usageLegend(_ title: String, color: Color, size: Int64?) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(title)
            Text(size.map(diskSize) ?? "Unavailable")
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    private func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        guard model.connection.isConnected else {
            guard generation == loadGeneration else { return }
            summary = nil
            error = nil
            loading = false
            return
        }
        loading = true
        do {
            let result = try await model.fetchStorageSummary()
            guard generation == loadGeneration else { return }
            summary = result
            error = nil
            loading = false
        } catch {
            guard generation == loadGeneration else { return }
            summary = nil
            self.error = error.localizedDescription
            loading = false
        }
    }
}

// MARK: - Docker

private struct DockerSettingsPane: View {
    @Bindable var model: DesktopModel

    var body: some View {
        Form {
            Section {
                LabeledContent("Socket") {
                    CopyableValue(value: model.socketPath, label: "Docker Socket Path", singleLine: true)
                        .frame(maxWidth: 380, alignment: .trailing)
                }
                LabeledContent("Source") {
                    Text(model.socketSource.title)
                        .foregroundStyle(sourceForeground)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Connection")
            } footer: {
                Text("Macker uses MACKER_HOST to override its default socket. Relaunch the app after changing it.")
            }
        }
        .formStyle(.grouped)
        .padding()
    }

    private var sourceForeground: Color {
        if case .invalidEnvironment = model.socketSource { .orange } else { .primary }
    }
}

// MARK: - Kubernetes

private struct KubernetesSettingsPane: View {
    @Bindable var model: DesktopModel

    private let docsURL = URL(string: "https://github.com/macker-io/macker/blob/main/docs/k3s.md")!

    var body: some View {
        Form {
            Section {
                switch model.kubernetesPhase {
                case .offline:
                    Text("Connect to Macker to load Kubernetes status.")
                        .foregroundStyle(.secondary)
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                case .unknown(let message):
                    Text(message)
                        .foregroundStyle(.orange)
                case .disabled(let status), .transitioning(let status), .ready(let status):
                    Toggle(isOn: Binding(
                        get: { model.isKubernetesEnabled },
                        set: { model.setKubernetesEnabled($0) }
                    )) {
                        Text("Enable Kubernetes")
                    }
                    .disabled(!model.canChangeKubernetes)

                    LabeledContent("State") {
                        Text(status.state)
                            .textSelection(.enabled)
                    }
                    LabeledContent("API") {
                        Text(status.endpoint ?? "—")
                            .foregroundStyle(status.endpoint == nil ? .secondary : .primary)
                            .textSelection(.enabled)
                    }
                    if let detail = status.detail, !detail.isEmpty {
                        LabeledContent("Detail") {
                            Text(detail)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                                .textSelection(.enabled)
                        }
                    }
                    if case .transitioning = model.kubernetesPhase {
                        ProgressView()
                            .controlSize(.small)
                    }
                    if let error = model.kubernetesActionError {
                        Text(error)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("Cluster")
            } footer: {
                Text("Single-node K3s requires the dedicated K3s kernel. Turning it off stops the cluster without deleting its data.")
            }

            Section {
                Link("K3s documentation", destination: docsURL)
            } footer: {
                Text("See docs/k3s.md for kernel, iptables, and ClusterIP limits of the current experiment.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .task(id: settingsLoadToken) {
            model.loadKubernetesStatus()
        }
    }

    private var settingsLoadToken: String {
        "\(model.connection.isConnected)-\(model.refreshEpoch)"
    }
}
