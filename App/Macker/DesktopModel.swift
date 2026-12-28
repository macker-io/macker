import AppKit
import Foundation
import Observation

@Observable
final class DesktopModel {
    /// Distinct from Docker resource snapshots — never invent an empty Pods table from Docker data.
    enum KubernetesPhase: Equatable {
        case offline
        case loading
        case unknown(message: String)
        /// not-created / stopped — show Enable toggle off.
        case disabled(DesktopDaemonClient.K3sStatus)
        /// busy / initializing — toggle disabled; optional low-frequency poll.
        case transitioning(DesktopDaemonClient.K3sStatus)
        case ready(DesktopDaemonClient.K3sStatus)

        var status: DesktopDaemonClient.K3sStatus? {
            switch self {
            case .disabled(let status), .transitioning(let status), .ready(let status): status
            case .offline, .loading, .unknown: nil
            }
        }
    }

    enum Connection: Equatable {
        case connecting
        case connected(version: String)
        /// `/version` verified macker, but the resource snapshot could not be refreshed.
        case degraded(version: String)
        case disconnected(reason: String)

        var title: String {
            switch self {
            case .connecting: "Connecting to Macker"
            case .connected: "Macker is Running"
            case .degraded: "Macker — Resource Refresh Failed"
            case .disconnected: "Macker is Offline"
            }
        }

        var symbol: String {
            switch self {
            case .connecting: "shippingbox"
            case .connected: "shippingbox.fill"
            case .degraded, .disconnected: "exclamationmark.triangle"
            }
        }

        /// Daemon `/version` reached and identified as macker (includes degraded).
        var isConnected: Bool {
            switch self {
            case .connected, .degraded: true
            case .connecting, .disconnected: false
            }
        }
    }

    private(set) var connection: Connection = .connecting
    private(set) var isRefreshing = false
    /// Settings Recheck only — not tied to automatic resource refreshes.
    private(set) var isRechecking = false
    private(set) var resources: [ResourceKind: [ResourceRow]] = [:]
    private(set) var images: [ImageRow] = []
    private(set) var resourceOperation: String?
    private(set) var resourceProgress: DesktopDaemonClient.ImageProgress?
    var resourceError: String?
    /// Hides the middle-column status toast until the next resource operation or error.
    private(set) var resourceStatusDismissed = false

    /// Progress / failure text for the floating middle-column status toast.
    var resourceStatusMessage: String? {
        guard !resourceStatusDismissed else { return nil }
        if let resourceOperation {
            return resourceProgress?.message ?? resourceOperation
        }
        return resourceError
    }

    var resourceStatusIsFailure: Bool {
        !resourceStatusDismissed && resourceOperation == nil && resourceError != nil
    }

    func dismissResourceStatus() {
        resourceStatusDismissed = true
        if resourceOperation == nil {
            resourceError = nil
        }
    }
    private(set) var hasSnapshot = false
    /// Bumped only on explicit Settings Recheck so data panes reload on demand.
    private(set) var refreshEpoch = 0
    private(set) var activity: DesktopDaemonClient.Activity?
    private(set) var activityUnavailable = false
    private(set) var fishEyeClosed = false
    // Both scenes share this selection so a menu bar shortcut opens the right row.
    var selection: ResourceKind? = .containers
    var selectedResourceID: String?
    var search = ""

    /// Shared by main Pods/Services and Settings → Kubernetes (one status + one mutation).
    private(set) var kubernetesPhase: KubernetesPhase = .offline
    private(set) var kubernetesActionError: String?
    private(set) var kubernetesMutating = false

    /// Live container Terminal sessions, keyed by container ID.
    let terminals = ContainerTerminalStore()
    @ObservationIgnored private let client: DesktopDaemonClient
    @ObservationIgnored private let bundledDaemon = BundledDaemonController()
    @ObservationIgnored private var didAttemptBundledDaemonStart = false
    @ObservationIgnored private var statusItem: NSStatusItem?
    @ObservationIgnored private var refreshPending = false
    @ObservationIgnored private var refreshWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var eventMonitor: Task<Void, Never>?
    @ObservationIgnored private var eventRefresh: Task<Void, Never>?
    @ObservationIgnored private var reconciliation: Task<Void, Never>?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var activityMonitor: Task<Void, Never>?
    @ObservationIgnored private var eyeBlink: Task<Void, Never>?
    @ObservationIgnored private var kubernetesLoadGeneration = 0
    @ObservationIgnored private var kubernetesMutationTask: Task<Void, Never>?
    @ObservationIgnored private var kubernetesPollTask: Task<Void, Never>?
    @ObservationIgnored private var kubernetesPendingEnabled: Bool?

    /// Bound to `NSStatusItem.isVisible`; restored from the app menu when hidden.
    private(set) var showInMenuBar = DesktopPreferences.showInMenuBar

    init(client: DesktopDaemonClient = .local()) {
        self.client = client
    }

    func attachStatusItem(_ item: NSStatusItem) {
        statusItem = item
        item.isVisible = showInMenuBar
    }

    func setShowInMenuBar(_ visible: Bool) {
        showInMenuBar = visible
        statusItem?.isVisible = visible
        DesktopPreferences.showInMenuBar = visible
    }

    private(set) var daemonPlatform: String?
    var socketPath: String { client.socketPath }
    var socketSource: DesktopDaemonClient.SocketSource { client.socketSource }
    var daemonVersion: String? {
        switch connection {
        case .connected(let version), .degraded(let version): version
        case .connecting, .disconnected: nil
        }
    }

    /// Fresh resource snapshot present — required before enabling mutating image actions.
    var canModifyResources: Bool {
        if case .connected = connection { return hasSnapshot && resourceOperation == nil }
        return false
    }
    var runningContainers: [ResourceRow] {
        (resources[.containers] ?? []).filter(\.isRunning)
    }

    var menuRunningCount: Int {
        if case .connected = connection { return runningContainers.count }
        return activity?.runningContainers ?? 0
    }

    var isBuilding: Bool { (activity?.activeBuilds ?? 0) > 0 }

    var fishAssetName: String {
        switch (menuRunningCount > 0, fishEyeClosed) {
        case (true, true): "MenuFishRunningBlink"
        case (true, false): "MenuFishRunning"
        case (false, true): "MenuFishIdleBlink"
        case (false, false): "MenuFishIdle"
        }
    }

    func startMonitoring() {
        guard eventMonitor == nil else { return }
        let client = self.client
        activityMonitor = Task { [weak self] in
            while !Task.isCancelled {
                let delay: Duration
                do {
                    let state = try await client.activity()
                    guard !Task.isCancelled, let self else { return }
                    setActivity(state, unavailable: false)
                    // Build activity is not part of Docker's resource event stream.
                    delay = (state?.activeBuilds ?? 0) > 0 ? .seconds(5) : .seconds(20)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    setActivity(nil, unavailable: true)
                    delay = .seconds(30)
                }
                do { try await Task.sleep(for: delay, tolerance: .seconds(1)) } catch { return }
            }
        }
        eventMonitor = Task { [weak self] in
            var retryDelay = 5
            while !Task.isCancelled {
                var subscribed = false
                for await _ in client.resourceEvents() {
                    guard !Task.isCancelled, let self else { return }
                    subscribed = true
                    scheduleEventRefresh()
                }
                guard !Task.isCancelled, self != nil else { return }
                if subscribed {
                    // Check connection state promptly when a previously live stream ends.
                    self?.scheduleEventRefresh()
                    retryDelay = 5
                }
                do { try await Task.sleep(for: .seconds(retryDelay), tolerance: .seconds(1)) } catch { return }
                retryDelay = min(retryDelay * 2, 60)
            }
        }
        reconciliation = Task { [weak self] in
            while !Task.isCancelled {
                // Covers older daemons, missed events and changes with no matching event.
                do { try await Task.sleep(for: .seconds(60), tolerance: .seconds(5)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                refresh()
            }
        }
    }

    private func scheduleEventRefresh() {
        guard eventRefresh == nil else { return }
        eventRefresh = Task { [weak self] in
            // Create/start and stop/die can arrive together; they only need one snapshot.
            do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            eventRefresh = nil
            refresh(afterCurrent: true)
        }
    }

    private func setActivity(_ state: DesktopDaemonClient.Activity?, unavailable: Bool) {
        if activity != state { activity = state }
        if activityUnavailable != unavailable { activityUnavailable = unavailable }
        guard isBuilding else {
            eyeBlink?.cancel()
            eyeBlink = nil
            if fishEyeClosed { fishEyeClosed = false }
            return
        }
        guard eyeBlink == nil else { return }
        eyeBlink = Task { [weak self] in
            while !Task.isCancelled {
                if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self?.fishEyeClosed = true
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    self?.fishEyeClosed = false
                }
                do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            }
        }
    }

    var canStartBundledDaemon: Bool {
        client.socketSource == .applicationSupport && bundledDaemon.bundledBinaryURL != nil
    }

    var isManagingBundledDaemon: Bool {
        bundledDaemon.isRunningManagedProcess
    }

    func startBundledDaemonAndRefresh() {
        didAttemptBundledDaemonStart = false
        refresh()
    }

    func stopBundledDaemon() {
        bundledDaemon.stopIfManaged()
    }

    private func tryStartBundledDaemonAndProbe() async -> DesktopDaemonClient.Version? {
        guard !didAttemptBundledDaemonStart, canStartBundledDaemon else { return nil }
        didAttemptBundledDaemonStart = true
        guard bundledDaemon.startIfNeeded(socketSource: client.socketSource) else { return nil }
        connection = .connecting
        for _ in 0..<40 {
            if Task.isCancelled { return nil }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return nil }
            if let version = try? await client.probeVersion() {
                return version
            }
            if !bundledDaemon.isRunningManagedProcess {
                return try? await client.probeVersion()
            }
        }
        return nil
    }

    func refresh(afterCurrent: Bool = false) {
        guard !isRefreshing else {
            if afterCurrent { refreshPending = true }
            return
        }
        isRefreshing = true
        let client = self.client
        request = Task { [weak self] in
            defer { self?.finishRefresh() }
            let version: DesktopDaemonClient.Version
            do {
                version = try await client.probeVersion()
            } catch let initialError {
                guard !Task.isCancelled, let self else { return }
                if let startedVersion = await self.tryStartBundledDaemonAndProbe() {
                    version = startedVersion
                } else {
                    guard !Task.isCancelled else { return }
                    daemonPlatform = nil
                    connection = .disconnected(reason: initialError.localizedDescription)
                    if !kubernetesMutating {
                        kubernetesPhase = .offline
                        stopKubernetesPolling()
                    }
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            daemonPlatform = version.runtimePlatform
            do {
                let snapshot = try await client.resourceSnapshot(version: version)
                // Blocking I/O may outlive Task.cancel; only apply if this refresh is still current.
                guard !Task.isCancelled else { return }
                connection = .connected(version: snapshot.version)
                resources = Dictionary(uniqueKeysWithValues: ResourceKind.allCases.map { ($0, snapshot.rows(for: $0)) })
                images = snapshot.imageRows()
                hasSnapshot = true
                pruneTerminalSessions()
            } catch {
                guard !Task.isCancelled else { return }
                // Keep the last good snapshot and selection; mutations require a fresh snapshot.
                connection = .degraded(version: version.Version)
            }
        }
    }

    private func finishRefresh() {
        isRefreshing = false
        let waiters = refreshWaiters
        refreshWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if refreshPending {
            refreshPending = false
            refresh()
        }
    }

    /// Wait for an in-flight resource refresh, or start one and wait for it to finish.
    private func refreshAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            refreshWaiters.append(continuation)
            if !isRefreshing {
                refresh()
            }
        }
    }

    /// Explicit Settings Recheck: reuse/wait for refresh, then bump epoch for on-demand panes.
    func recheckConnection() {
        guard !isRechecking else { return }
        isRechecking = true
        Task { [weak self] in
            guard let self else { return }
            await refreshAndWait()
            refreshEpoch &+= 1
            isRechecking = false
        }
    }

    func performImageOperation(_ operation: DesktopDaemonClient.ImageOperation) {
        guard canModifyResources else { return }
        resourceError = nil
        resourceProgress = nil
        resourceStatusDismissed = false
        resourceOperation = operation.title
        let client = self.client
        let updateProgress: @Sendable (DesktopDaemonClient.ImageProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.resourceOperation == operation.title else { return }
                self.resourceProgress = progress
            }
        }
        Task { [weak self] in
            do {
                try await client.perform(operation, onProgress: updateProgress)
            } catch {
                self?.resourceStatusDismissed = false
                self?.resourceError = error.localizedDescription
            }
            self?.resourceProgress = nil
            self?.resourceOperation = nil
            self?.refresh(afterCurrent: true)
        }
    }

    func createContainer(_ config: DesktopDaemonClient.NewContainer) {
        performResourceOperation(config.start ? "Creating and Starting Container" : "Creating Container") { client in
            try await client.createContainer(config)
        }
    }

    func performContainerOperation(_ operation: DesktopDaemonClient.ContainerOperation, container id: String) {
        performResourceOperation(operation.title) { client in
            try await client.perform(operation, container: id)
        }
    }

    func deleteNetwork(_ id: String) {
        performResourceOperation("Deleting Network") { client in
            try await client.deleteNetwork(id)
        }
    }

    func createVolume(_ name: String) {
        performResourceOperation("Creating Volume") { client in
            try await client.createVolume(name)
        }
    }

    func volumeFiles(_ row: ResourceRow) async throws -> VolumeFiles {
        try await client.volumeFiles(name: row.id, mountPoint: row.tertiary)
    }

    func exportVolume(_ name: String, to destination: URL) {
        performResourceOperation("Exporting Volume") { client in
            try await client.exportVolume(name, destination: destination)
        }
    }

    func cloneVolume(_ name: String, as newName: String) {
        performResourceOperation("Cloning Volume") { client in
            try await client.cloneVolume(name, as: newName)
        }
    }

    func deleteVolume(_ name: String) {
        guard resources[.volumes]?.first(where: { $0.id == name })?.volumeInfo?.isInUse == false else { return }
        performResourceOperation("Deleting Volume") { client in
            try await client.deleteVolume(name)
        }
    }

    private func performResourceOperation(
        _ title: String, perform: @escaping (DesktopDaemonClient) async throws -> Void
    ) {
        guard canModifyResources else { return }
        resourceError = nil
        resourceProgress = nil
        resourceStatusDismissed = false
        resourceOperation = title
        let client = self.client
        Task { [weak self] in
            do {
                try await perform(client)
            } catch {
                self?.resourceStatusDismissed = false
                self?.resourceError = error.localizedDescription
            }
            self?.resourceOperation = nil
            self?.refresh(afterCurrent: true)
        }
    }

    func fetchImageInspection(_ id: String, platform: String?) async throws -> DesktopDaemonClient.ImageInspection {
        try await client.imageInspection(id, platform: platform)
    }

    func fetchContainerLogs(_ id: String, tail: Int = 1000) async throws -> [DesktopDaemonClient.LogLine] {
        try await client.containerLogs(id, tail: tail)
    }

    func fetchContainerStats(_ id: String) async throws -> DesktopDaemonClient.ContainerStats {
        try await client.containerStats(id)
    }

    func listContainerDirectory(_ id: String, path: String) async throws -> [DesktopDaemonClient.ContainerFile] {
        try await client.listContainerDirectory(id, path: path)
    }

    func readContainerFile(_ id: String, path: String, limit: Int? = nil) async throws -> Data {
        try await client.readContainerFile(id, path: path, limit: limit)
    }

    func downloadContainerFile(_ id: String, path: String, to destination: URL) async throws {
        try await client.downloadContainerFile(id, path: path, to: destination)
    }

    func openContainerShell(_ id: String) async throws -> ContainerShellSession {
        try await client.openContainerShell(id)
    }

    /// Running containers keep their Terminal; stop, delete, or disappear clears it.
    private func pruneTerminalSessions() {
        let running = Set((resources[.containers] ?? []).compactMap { $0.isRunning ? $0.id : nil })
        terminals.retainRunning(running)
    }

    /// Hostname for the selected container. Nil until inspect returns, or when inspect fails.
    private(set) var containerHostname: String?
    private(set) var containerHostnameID: String?

    func loadContainerHostname(_ id: String) async {
        if containerHostnameID != id {
            containerHostname = nil
            containerHostnameID = id
        }
        do {
            let hostname = try await client.containerHostname(id)
            guard !Task.isCancelled, containerHostnameID == id else { return }
            containerHostname = hostname.isEmpty ? nil : hostname
        } catch {
            guard !Task.isCancelled, containerHostnameID == id else { return }
            containerHostname = nil
        }
    }

    func showContainer(_ id: String) {
        selection = .containers
        search = ""
        selectedResourceID = id
    }

    /// On-demand Settings reads; not polled with the resource refresh loop.
    func fetchContainerNetworkSummary() async throws -> DesktopDaemonClient.ContainerNetworkSummary {
        try await client.containerNetworkSummary()
    }

    func saveDefaultBridgeSubnet(_ subnet: String?) async throws -> DesktopDaemonClient.ContainerNetworkSummary {
        try await client.saveDefaultBridgeSubnet(subnet)
    }

    func fetchStorageSummary() async throws -> DesktopDaemonClient.StorageSummary {
        try await client.storageSummary()
    }

    /// Host system proxy snapshot (mode / enabled protocols only). Local, not daemon.
    func hostProxySummary() -> DesktopDaemonClient.HostProxySummary {
        DesktopDaemonClient.hostProxySummary()
    }

    /// Toggle reflection: pending user intent while mutating, else daemon-backed enabled states.
    var isKubernetesEnabled: Bool {
        if let pending = kubernetesPendingEnabled { return pending }
        switch kubernetesPhase {
        case .ready, .transitioning: return true
        case .disabled, .offline, .loading, .unknown: return false
        }
    }

    var canChangeKubernetes: Bool {
        guard connection.isConnected, !kubernetesMutating else { return false }
        switch kubernetesPhase {
        case .disabled, .ready: return true
        case .offline, .loading, .unknown, .transitioning: return false
        }
    }

    /// Entering Pods/Services or Settings → Kubernetes: read-only GET status (shared).
    func loadKubernetesStatus() {
        // Mutation owns the confirming GET — do not race a second status read.
        guard !kubernetesMutating else { return }
        kubernetesLoadGeneration &+= 1
        let generation = kubernetesLoadGeneration
        guard connection.isConnected else {
            kubernetesPhase = .offline
            kubernetesActionError = nil
            stopKubernetesPolling()
            return
        }
        if kubernetesPhase.status == nil {
            kubernetesPhase = .loading
        }
        let client = self.client
        Task { [weak self] in
            do {
                let status = try await client.k3sStatus()
                guard let self, generation == self.kubernetesLoadGeneration, !self.kubernetesMutating else { return }
                applyKubernetesStatus(status)
            } catch {
                guard let self, generation == self.kubernetesLoadGeneration, !self.kubernetesMutating else { return }
                kubernetesPhase = .unknown(message: error.localizedDescription)
                stopKubernetesPolling()
            }
        }
    }

    /// Explicit user toggle only — never DELETE / never rewrite daemon env.
    func setKubernetesEnabled(_ enabled: Bool) {
        guard canChangeKubernetes, enabled != isKubernetesEnabled else { return }
        kubernetesActionError = nil
        kubernetesPendingEnabled = enabled
        kubernetesMutating = true
        // Invalidate in-flight loads and stop poll until confirming GET finishes.
        stopKubernetesPolling()
        kubernetesLoadGeneration &+= 1
        kubernetesMutationTask?.cancel()
        let client = self.client
        kubernetesMutationTask = Task { [weak self] in
            do {
                if enabled {
                    try await client.k3sStart()
                } else {
                    try await client.k3sStop()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                kubernetesActionError = error.localizedDescription
            }
            guard let self, !Task.isCancelled else { return }
            // Hold the mutation lock through the confirming GET.
            await reloadKubernetesStatusAfterMutation()
            guard !Task.isCancelled else { return }
            kubernetesPendingEnabled = nil
            kubernetesMutating = false
            kubernetesMutationTask = nil
            syncKubernetesPolling()
        }
    }

    private func reloadKubernetesStatusAfterMutation() async {
        kubernetesLoadGeneration &+= 1
        let generation = kubernetesLoadGeneration
        do {
            let status = try await client.k3sStatus()
            guard generation == kubernetesLoadGeneration else { return }
            applyKubernetesStatus(status)
        } catch {
            guard generation == kubernetesLoadGeneration else { return }
            kubernetesPhase = .unknown(message: error.localizedDescription)
            stopKubernetesPolling()
        }
    }

    private func applyKubernetesStatus(_ status: DesktopDaemonClient.K3sStatus) {
        switch status.state {
        case "not-created", "stopped":
            kubernetesPhase = .disabled(status)
        case "busy", "initializing":
            kubernetesPhase = .transitioning(status)
        case "ready":
            kubernetesPhase = .ready(status)
        default:
            kubernetesPhase = .unknown(message: "Unrecognized Kubernetes state “\(status.state)”.")
        }
        // During mutation the confirming GET owns phase; resume poll only after the lock drops.
        if !kubernetesMutating {
            syncKubernetesPolling()
        }
    }

    private func syncKubernetesPolling() {
        let shouldPoll: Bool = {
            if kubernetesMutating { return false }
            if case .transitioning = kubernetesPhase { return true }
            return false
        }()
        if shouldPoll {
            guard kubernetesPollTask == nil else { return }
            kubernetesPollTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    let stillNeeded: Bool = {
                        if self.kubernetesMutating { return false }
                        if case .transitioning = self.kubernetesPhase { return true }
                        return false
                    }()
                    guard stillNeeded else {
                        self.kubernetesPollTask = nil
                        return
                    }
                    // Soft re-read; serial await so rounds never overlap.
                    await self.pollKubernetesStatus()
                }
            }
        } else {
            stopKubernetesPolling()
        }
    }

    private func pollKubernetesStatus() async {
        guard connection.isConnected, !kubernetesMutating else { return }
        let generation = kubernetesLoadGeneration
        do {
            let status = try await client.k3sStatus()
            guard !Task.isCancelled, generation == kubernetesLoadGeneration, !kubernetesMutating else { return }
            applyKubernetesStatus(status)
        } catch {
            // Keep the last phase during transitional polling.
        }
    }

    private func stopKubernetesPolling() {
        kubernetesPollTask?.cancel()
        kubernetesPollTask = nil
    }

    deinit {
        eventMonitor?.cancel()
        eventRefresh?.cancel()
        reconciliation?.cancel()
        request?.cancel()
        activityMonitor?.cancel()
        eyeBlink?.cancel()
        kubernetesMutationTask?.cancel()
        kubernetesPollTask?.cancel()
    }
}
