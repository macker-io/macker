import Darwin
import Dispatch
import Foundation
import MackerTransport
import OSLog
import SystemConfiguration
import struct os.OSAllocatedUnfairLock

nonisolated struct DesktopDaemonClient: Sendable {
    /// Failure-only diagnostics for `probeVersion` / `resourceSnapshot` GETs (no happy-path polling noise).
    private static let resourceRefreshLog = Logger(subsystem: "io.macker.app", category: "ResourceRefresh")
    private static let resourceTimeoutSeconds = 8

    /// Schema CodingKeys only — never JSON values (resource names, IDs, paths).
    private static let resourceRefreshCodingKeys: Set<String> = [
        "Version", "Platform", "Name", "Os", "Arch",
        "Id", "Names", "Image", "ImageID", "State", "Status", "Ports",
        "IP", "PrivatePort", "PublicPort", "Type",
        "RepoTags", "Size", "Created", "Containers",
        "Driver", "EnableIPv6", "Internal", "IPAM", "Config", "Subnet", "Gateway",
        "Volumes", "Mountpoint", "Scope",
    ]

    enum SocketSource: Sendable, Equatable {
        case environment
        case applicationSupport
        /// `MACKER_HOST` was set but not a usable absolute unix path; Application Support is used instead.
        case invalidEnvironment

        var title: String {
            switch self {
            case .environment: "MACKER_HOST"
            case .applicationSupport: "Application Support"
            case .invalidEnvironment: "Invalid MACKER_HOST — using Application Support"
            }
        }
    }

    private struct DiskIOCacheEntry: Sendable {
        let sampledAt: ContinuousClock.Instant
        let counters: (read: UInt64, write: UInt64)?
    }

    private static let guestDiskIOInterval: Duration = .seconds(5)

    let socketPath: String
    let socketSource: SocketSource
    /// Per-client failed-route set so concurrent clients do not share recovery state.
    private let resourceRefreshFailedRoutes = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Per-client throttle cache for legacy daemons that omit `blkio_stats`.
    private let guestDiskIOCache = OSAllocatedUnfairLock(initialState: [String: DiskIOCacheEntry]())

    struct Version: Decodable, Sendable {
        let Version: String
        let Platform: Platform
        let Os: String?
        let Arch: String?

        struct Platform: Decodable, Sendable { let Name: String }

        var runtimePlatform: String? {
            guard let Os, let Arch else { return nil }
            return "\(Os)/\(Arch)"
        }
    }

    private struct VolumeList: Decodable {
        let Volumes: [DaemonSnapshot.Volume]?
    }

    private struct APIError: Decodable { let message: String }

    private struct RequestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func local(environment: [String: String] = ProcessInfo.processInfo.environment) -> Self {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL.applicationSupportDirectory
        let fallback = support.appending(path: "io.macker.daemon/macker.sock").path
        let override = environment["MACKER_HOST"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !override.isEmpty else {
            return Self(socketPath: fallback, socketSource: .applicationSupport)
        }
        let path = String(override.trimmingPrefix("unix://"))
        if path.hasPrefix("/") {
            return Self(socketPath: path, socketSource: .environment)
        }
        return Self(socketPath: fallback, socketSource: .invalidEnvironment)
    }

    struct Activity: Decodable, Equatable, Sendable {
        let runningContainers: Int
        let activeBuilds: Int
    }

    func activity() async throws -> Activity? {
        try await offMain {
            let response = try response("/macker/status")
            // Older Macker daemons do not expose build status.
            return response.statusCode == 404 ? nil : try decode(response)
        }
    }

    /// Yields on subscription and on resource changes. Every signal means "reload the snapshot".
    func resourceEvents() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let socket = OSAllocatedUnfairLock(initialState: (fd: Int32?.none, cancelled: false))
        continuation.onTermination = { _ in
            socket.withLock { state in
                state.cancelled = true
                // Wake a blocking read without closing a descriptor that the reader still owns.
                if let fd = state.fd { _ = Darwin.shutdown(fd, SHUT_RDWR) }
            }
        }

        DispatchQueue.global(qos: .utility).async {
            defer { continuation.finish() }
            do {
                var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: Self.resourceTimeoutSeconds)
                defer {
                    socket.withLock { $0.fd = nil }
                    reader.close()
                }
                let fd = reader.socketFD
                guard socket.withLock({ state in
                    guard !state.cancelled else { return false }
                    state.fd = fd
                    return true
                }) else { return }

                let version: Version = try decode(exchange(&reader, method: "GET", path: "/version", closeConnection: false))
                try requireMacker(version: version)
                let path = Self.path("/events", [("filters", #"{"type":["container","image","network","volume"]}"#)])
                try reader.send(method: "GET", path: path, body: nil)
                let head = try reader.readHead()
                guard head.statusCode == 200 else { return }

                // The handshake is timed, but an idle event stream is healthy indefinitely.
                var timeout = timeval()
                guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else { return }
                continuation.yield(())
                try reader.readBodyLines(status: head.statusCode, headers: head.headers) { _ in
                    continuation.yield(())
                }
            } catch {
                // EOF and socket failures both end the stream; reconnect is paced by the model.
            }
        }
        return stream
    }

    func snapshot() async throws -> DaemonSnapshot {
        try await offMain { try loadSnapshot() }
    }

    /// macOS system proxy mode and enabled protocols only — no hosts, credentials, or PAC URL.
    struct HostProxySummary: Sendable, Equatable {
        enum Mode: String, Sendable {
            case off = "Off"
            case manual = "Manual"
            case automatic = "Automatic"
            /// WPAD / Proxy Auto-Discovery — a mode, not a protocol row.
            case autoDiscovery = "Auto Discovery"
            /// Proxies configured on a network service (`__SCOPED__`), not system-wide.
            case scoped = "Scoped"
            case unavailable = "Unavailable"
        }

        let mode: Mode
        /// Enabled proxy protocols (HTTP, HTTPS, SOCKS, FTP). Auto Discovery is a mode, not listed here.
        let enabledProtocols: [String]
    }

    /// Default `bridge` network from the daemon — CIDR / gateway / IPv6 when present.
    struct ContainerNetworkSummary: Sendable, Equatable {
        let available: Bool
        let subnet: String?
        let gateway: String?
        let ipv6Enabled: Bool
        let subnet6: String?
        let gateway6: String?
        var writable = false
        var pendingSubnet: String?
        var pendingError: String?
    }

    private struct DefaultBridgeSettings: Decodable {
        let subnet: String
        let gateway: String
        let ipv6Enabled: Bool
        let subnet6: String
        let gateway6: String
        let pendingSubnet: String?
        let pendingError: String?

        var summary: ContainerNetworkSummary {
            ContainerNetworkSummary(
                available: true, subnet: subnet, gateway: gateway, ipv6Enabled: ipv6Enabled,
                subnet6: subnet6.isEmpty ? nil : subnet6, gateway6: gateway6.isEmpty ? nil : gateway6,
                writable: true, pendingSubnet: pendingSubnet, pendingError: pendingError
            )
        }
    }

    private static let defaultBridgePath = "/macker/network/default-bridge"

    /// Store path + daemon-reported volume capacity, plus local image store bytes (`LayersSize`).
    struct StorageSummary: Sendable, Equatable {
        let dockerRootDir: String
        /// Nil when the daemon omits capacity or an older daemon lacks `GET /macker/storage` — never guessed locally.
        let volumeTotalCapacity: Int64?
        let volumeAvailableCapacity: Int64?
        let storeAllocatedBytes: Int64?
        let imageCacheAllocatedBytes: Int64?
        let appAllocatedBytes: Int64?
        /// Nil when `GET /system/df` fails or omits `LayersSize` — never coerced to 0 on failure.
        let layersSize: Int64?
        let requiresDaemonUpdate: Bool
    }

    struct K3sStatus: Decodable, Sendable, Equatable {
        let state: String
        let endpoint: String?
        let detail: String?
    }

    /// Verifies the socket speaks macker via `GET /version`; does not load resources.
    func probeVersion() async throws -> Version {
        try await offMain {
            let version: Version = try resourceGet(route: "version", path: "/version")
            guard version.Platform.Name == "macker" else {
                throw RequestError(message: "The selected socket does not belong to mackerd.")
            }
            return version
        }
    }

    /// Resource lists only; caller supplies a version already verified by `probeVersion()`.
    func resourceSnapshot(version: Version) async throws -> DaemonSnapshot {
        try await offMain {
            try DaemonSnapshot(
                version: version.Version,
                runtimePlatform: version.runtimePlatform,
                containers: resourceGet(route: "containers", path: "/v1.41/containers/json?all=1"),
                images: resourceGet(route: "images", path: "/v1.41/images/json?all=1"),
                networks: resourceGet(route: "networks", path: "/v1.41/networks"),
                volumes: (resourceGet(route: "volumes", path: "/v1.41/volumes") as VolumeList).Volumes ?? []
            )
        }
    }

    /// Read-only macOS system proxy snapshot. Does not configure or apply proxies to containers.
    static func hostProxySummary() -> HostProxySummary {
        guard let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
            return HostProxySummary(mode: .unavailable, enabledProtocols: [])
        }
        func enabled(in dict: [String: Any], _ key: CFString) -> Bool {
            (dict[key as String] as? NSNumber)?.boolValue ?? false
        }
        func protocols(in dict: [String: Any]) -> [String] {
            var list: [String] = []
            if enabled(in: dict, kSCPropNetProxiesHTTPEnable) { list.append("HTTP") }
            if enabled(in: dict, kSCPropNetProxiesHTTPSEnable) { list.append("HTTPS") }
            if enabled(in: dict, kSCPropNetProxiesSOCKSEnable) { list.append("SOCKS") }
            if enabled(in: dict, kSCPropNetProxiesFTPEnable) { list.append("FTP") }
            return list
        }
        let globalProtocols = protocols(in: proxies)
        let globalPAC = enabled(in: proxies, kSCPropNetProxiesProxyAutoConfigEnable)
        let globalAutoDiscovery = enabled(in: proxies, kSCPropNetProxiesProxyAutoDiscoveryEnable)

        var scopedProtocols: [String] = []
        var scopedPAC = false
        var scopedAutoDiscovery = false
        if let scoped = proxies["__SCOPED__"] as? [String: Any] {
            for value in scoped.values {
                guard let iface = value as? [String: Any] else { continue }
                for name in protocols(in: iface) where !scopedProtocols.contains(name) {
                    scopedProtocols.append(name)
                }
                if enabled(in: iface, kSCPropNetProxiesProxyAutoConfigEnable) { scopedPAC = true }
                if enabled(in: iface, kSCPropNetProxiesProxyAutoDiscoveryEnable) { scopedAutoDiscovery = true }
            }
        }
        let scopedActive = !scopedProtocols.isEmpty || scopedPAC || scopedAutoDiscovery

        var enabledProtocols: [String] = []
        for name in globalProtocols + scopedProtocols where !enabledProtocols.contains(name) {
            enabledProtocols.append(name)
        }
        let mode: HostProxySummary.Mode
        if globalPAC {
            mode = .automatic
        } else if !globalProtocols.isEmpty {
            mode = .manual
        } else if globalAutoDiscovery {
            mode = .autoDiscovery
        } else if scopedActive {
            mode = .scoped
        } else {
            mode = .off
        }
        return HostProxySummary(mode: mode, enabledProtocols: enabledProtocols)
    }

    func containerNetworkSummary() async throws -> ContainerNetworkSummary {
        try await offMain {
            try requireMacker()
            let settings = try response(Self.defaultBridgePath)
            if settings.statusCode != 404 {
                let bridge: DefaultBridgeSettings = try decode(settings)
                return bridge.summary
            }
            let networks: [DaemonSnapshot.Network] = try get("/v1.41/networks")
            guard let bridge = networks.first(where: { $0.Name == "bridge" }) else {
                return ContainerNetworkSummary(
                    available: false, subnet: nil, gateway: nil,
                    ipv6Enabled: false, subnet6: nil, gateway6: nil
                )
            }
            let configs = bridge.IPAM.Config ?? []
            let v4 = configs.first { !$0.Subnet.contains(":") }
            let v6 = configs.first { $0.Subnet.contains(":") }
            return ContainerNetworkSummary(
                available: true,
                subnet: v4.flatMap { $0.Subnet.isEmpty ? nil : $0.Subnet },
                gateway: v4.flatMap { $0.Gateway.isEmpty ? nil : $0.Gateway },
                ipv6Enabled: bridge.EnableIPv6,
                subnet6: v6.flatMap { $0.Subnet.isEmpty ? nil : $0.Subnet },
                gateway6: v6.flatMap { $0.Gateway.isEmpty ? nil : $0.Gateway }
            )
        }
    }

    func saveDefaultBridgeSubnet(_ subnet: String?) async throws -> ContainerNetworkSummary {
        try await offMain {
            // Verify the peer on the same connection used for mutation.
            var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 5)
            defer { reader.close() }
            let version: Version = try decode(exchange(&reader, method: "GET", path: "/version", closeConnection: false))
            try requireMacker(version: version)
            let reply: (statusCode: Int, body: Data)
            if let subnet {
                reply = try exchange(&reader, method: "PUT", path: Self.defaultBridgePath,
                                     body: JSONEncoder().encode(["subnet": subnet]))
            } else {
                reply = try exchange(&reader, method: "DELETE", path: Self.defaultBridgePath + "/pending")
            }
            if reply.statusCode == 404 {
                throw RequestError(message: "Update the Macker daemon to edit the default bridge.")
            }
            let bridge: DefaultBridgeSettings = try decode(reply)
            return bridge.summary
        }
    }

    private static func appAllocatedBytes() -> Int64? {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return nil }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey]
        var failed = false
        guard let files = FileManager.default.enumerator(
            at: app, includingPropertiesForKeys: Array(keys),
            errorHandler: { _, _ in failed = true; return false }
        ) else { return nil }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys) else { return nil }
            if values.isRegularFile == true, let size = values.totalFileAllocatedSize {
                total += Int64(size)
            }
        }
        return failed ? nil : total
    }

    func storageSummary() async throws -> StorageSummary {
        try await offMain {
            try requireMacker()

            struct DaemonStorage: Decodable {
                let storePath: String
                let totalCapacity: Int64?
                let availableCapacity: Int64?
                let freeCapacity: Int64?
                let storeAllocatedBytes: Int64?
                let imageCacheAllocatedBytes: Int64?
            }
            struct Info: Decodable { let DockerRootDir: String }
            struct DiskUsage: Decodable { let LayersSize: Int64? }

            // Capacity and LayersSize load independently — failure of one must not wipe the other or become 0.
            var dockerRootDir = ""
            var volumeTotal: Int64?
            var volumeAvailable: Int64?
            var storeAllocated: Int64?
            var imageCacheAllocated: Int64?
            var layersSize: Int64?
            var loaded = false
            var requiresDaemonUpdate = false

            do {
                let storageResponse = try response("/macker/storage?usage=1", timeoutSeconds: 30)
                if storageResponse.statusCode == 404 {
                    // Older daemon: capacity stays unavailable; never probe the app host filesystem.
                    requiresDaemonUpdate = true
                } else {
                    let storage: DaemonStorage = try decode(storageResponse)
                    dockerRootDir = storage.storePath
                    if let total = storage.totalCapacity, total > 0,
                       let available = storage.freeCapacity ?? storage.availableCapacity, available >= 0 {
                        volumeTotal = total
                        volumeAvailable = available
                    }
                    storeAllocated = storage.storeAllocatedBytes
                    imageCacheAllocated = storage.imageCacheAllocatedBytes
                    loaded = true
                }
            } catch {
                // Capacity endpoint failed independently.
            }

            if dockerRootDir.isEmpty {
                do {
                    let info: Info = try get("/info")
                    dockerRootDir = info.DockerRootDir
                    loaded = true
                } catch {
                    // Path display unavailable; capacity stays nil.
                }
            }

            do {
                let usage: DiskUsage = try get("/system/df")
                layersSize = usage.LayersSize
                loaded = true
            } catch {
                // LayersSize stays nil — do not treat failure as 0.
            }

            guard loaded || requiresDaemonUpdate else {
                throw RequestError(message: "Unable to load storage from the daemon.")
            }
            return StorageSummary(
                dockerRootDir: dockerRootDir.isEmpty ? "—" : dockerRootDir,
                volumeTotalCapacity: volumeTotal,
                volumeAvailableCapacity: volumeAvailable,
                storeAllocatedBytes: storeAllocated,
                imageCacheAllocatedBytes: imageCacheAllocated,
                appAllocatedBytes: Self.appAllocatedBytes(),
                layersSize: layersSize,
                requiresDaemonUpdate: requiresDaemonUpdate
            )
        }
    }

    func k3sStatus() async throws -> K3sStatus {
        try await offMain {
            try requireMacker()
            // Match CLI `DaemonAPI.get("/macker/k3s/status", timeoutSeconds: 15)`.
            return try get("/macker/k3s/status", timeoutSeconds: 15)
        }
    }

    /// Starts the K3s MicroVM (API may still be initializing). Matches CLI without `--wait` (300s).
    func k3sStart() async throws {
        try await offMain {
            try performK3sMutation {
                // Success body is a port binding; UI re-reads status and does not need it.
                try postOK("/macker/k3s/start", timeoutSeconds: 300)
            }
        }
    }

    /// Stops the MicroVM and keeps cluster data. Matches CLI (45s); daemon returns HTTP 204.
    func k3sStop() async throws {
        try await offMain {
            try performK3sMutation {
                try postOK("/macker/k3s/stop", timeoutSeconds: 45)
            }
        }
    }

    private func performK3sMutation(_ operation: () throws -> Void) throws {
        do {
            try requireMacker()
            try operation()
        } catch let error as RequestError {
            throw RequestError(message: Self.k3sErrorMessage(error.message))
        } catch {
            throw RequestError(message: Self.k3sErrorMessage(error.localizedDescription))
        }
    }

    private func offMain<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        // Blocking Unix I/O must not occupy the main actor or the cooperative executor.
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }

    @discardableResult
    private func requireMacker(version: Version? = nil) throws -> Version {
        let version: Version = try version ?? get("/version")
        guard version.Platform.Name == "macker" else {
            throw RequestError(message: "The selected socket does not belong to mackerd.")
        }
        return version
    }

    private func loadSnapshot() throws -> DaemonSnapshot {
        let version = try requireMacker()
        return try DaemonSnapshot(
            version: version.Version,
            runtimePlatform: version.runtimePlatform,
            containers: get("/v1.41/containers/json?all=1"),
            images: get("/v1.41/images/json?all=1"),
            networks: get("/v1.41/networks"),
            volumes: (get("/v1.41/volumes") as VolumeList).Volumes ?? []
        )
    }

    struct ImageConfiguration: Decodable, Sendable {
        struct EmptyObject: Decodable, Sendable {}

        let Cmd: [String]?
        let Entrypoint: [String]?
        let WorkingDir: String?
        let User: String?
        let ExposedPorts: [String: EmptyObject]?
        let Volumes: [String: EmptyObject]?
    }

    struct ImageInspection: Decodable, Sendable {
        let Config: ImageConfiguration
        let Created: String?
    }

    func imageInspection(_ id: String, platform: String?) async throws -> ImageInspection {
        try await offMain {
            try requireMacker()
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            let query = platform.map { "?platform=\(Self.queryEscape($0))" } ?? ""
            return try get("/v1.41/images/\(segment)/json\(query)")
        }
    }

    enum ImageOperation: Sendable {
        case pull(reference: String, platform: String?)
        case load(URL)
        case importRootfs(URL, repository: String, tag: String, platform: String?)
        case export(references: [String], platform: String?, destination: URL)
        case delete(String)

        var title: String {
            switch self {
            case .pull: "Pulling Image"
            case .load: "Loading Archive"
            case .importRootfs: "Importing Filesystem"
            case .export: "Exporting Image"
            case .delete: "Deleting Image"
            }
        }
    }

    struct ImageProgress: Sendable {
        let message: String
        let fraction: Double?
    }

    private struct ProgressLine: Decodable {
        struct Detail: Decodable { let current: Int64; let total: Int64 }
        let status: String?
        let stream: String?
        let progressDetail: Detail?
        let error: String?
    }

    func perform(_ operation: ImageOperation, onProgress: @escaping @Sendable (ImageProgress) -> Void) async throws {
        try await offMain {
            try requireMacker()
            switch operation {
            case .pull(let reference, let platform):
                // A name-only reference without a tag means “all tags” to the Engine API.
                let leaf = reference.split(separator: "/").last ?? ""
                let tag = reference.contains("@") || leaf.contains(":") ? nil : "latest"
                try transferImage(path: Self.path("/images/create", [("fromImage", reference), ("tag", tag), ("platform", platform)]), onProgress: onProgress)
            case .load(let archive):
                try transferImage(path: "/v1.41/images/load", archive: archive, onProgress: onProgress)
            case .importRootfs(let archive, let repository, let tag, let platform):
                let path = Self.path("/images/create", [
                    ("fromSrc", "-"), ("repo", repository), ("tag", tag), ("platform", platform),
                ])
                try transferImage(path: path, archive: archive, onProgress: onProgress)
            case .export(let references, let platform, let destination):
                try exportImage(references: references, platform: platform, destination: destination)
            case .delete(let reference):
                var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 30)
                defer { reader.close() }
                let segment = reference.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
                try reader.send(method: "DELETE", path: "/v1.41/images/\(segment)", body: nil)
                let head = try reader.readHead()
                try requireSuccess(reader: &reader, head: head)
            }
        }
    }

    struct NewContainer: Sendable {
        let image: String
        let platform: String?
        let name: String?
        let autoRemove: Bool
        let restartPolicy: String
        let start: Bool
        var environment: [String] = []
        var ports: [Port] = []
        var mounts: [Mount] = []
        var command: [String]? = nil
        var entrypoint: [String]? = nil
        var workingDirectory: String? = nil
        var nanoCPUs: Int64 = 0
        var memoryBytes: Int64 = 0

        struct Port: Sendable {
            let containerPort: UInt16
            let hostPort: UInt16
            let hostIP: String
            let protocolName: String
        }

        struct Mount: Sendable {
            let type: String
            let source: String
            let target: String
            let readOnly: Bool
        }

        func encodeBody() throws -> Data {
            var exposed: [String: [String: String]] = [:]
            var bindings: [String: [[String: String]]] = [:]
            for port in ports {
                let key = "\(port.containerPort)/\(port.protocolName)"
                exposed[key] = [:]
                bindings[key, default: []].append(["HostIp": port.hostIP, "HostPort": String(port.hostPort)])
            }
            var body: [String: Any] = [
                "Image": image,
                "Env": environment,
                "ExposedPorts": exposed,
                "HostConfig": [
                    "AutoRemove": autoRemove,
                    "NanoCpus": nanoCPUs,
                    "Memory": memoryBytes,
                    "RestartPolicy": ["Name": restartPolicy],
                    "PortBindings": bindings,
                    "Mounts": mounts.map {
                        ["Type": $0.type, "Source": $0.source, "Target": $0.target, "ReadOnly": $0.readOnly] as [String: Any]
                    },
                ],
            ]
            body["Cmd"] = command
            body["Entrypoint"] = entrypoint
            body["WorkingDir"] = workingDirectory
            return try JSONSerialization.data(withJSONObject: body)
        }
    }

    func createContainer(_ config: NewContainer) async throws {
        let id: String = try await offMain {
            try requireMacker()
            let body = try config.encodeBody()
            let path = Self.path("/containers/create", [("name", config.name), ("platform", config.platform)])
            struct Created: Decodable { let Id: String }

            func create() throws -> (statusCode: Int, body: Data) {
                var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 30)
                defer { reader.close() }
                return try exchange(&reader, method: "POST", path: path, body: body)
            }

            var result = try create()
            if result.statusCode == 404,
               (try? JSONDecoder().decode(APIError.self, from: result.body))?.message.hasPrefix("No such image:") == true {
                let leaf = config.image.split(separator: "/").last ?? ""
                let tag = config.image.contains("@") || leaf.contains(":") ? nil : "latest"
                let pullPath = Self.path("/images/create", [
                    ("fromImage", config.image), ("tag", tag), ("platform", config.platform),
                ])
                try transferImage(path: pullPath, onProgress: { _ in })
                result = try create()
            }
            let created: Created = try decode(result)
            return created.Id
        }

        if config.start {
            do {
                try await perform(.start, container: id)
            } catch {
                throw RequestError(message: "Container \(config.name ?? String(id.prefix(12))) was created, but could not start: \(error.localizedDescription)")
            }
        }
    }

    enum ContainerOperation: Sendable {
        case start, stop, restart
        /// `force` also stops a running container before removing it.
        case delete(force: Bool)

        var title: String {
            switch self {
            case .start: "Starting Container"
            case .stop: "Stopping Container"
            case .restart: "Restarting Container"
            case .delete: "Deleting Container"
            }
        }
    }

    func perform(_ operation: ContainerOperation, container id: String) async throws {
        try await offMain {
            try requireMacker()
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            let method: String
            let path: String
            switch operation {
            case .start: (method, path) = ("POST", "/v1.41/containers/\(segment)/start")
            case .stop: (method, path) = ("POST", "/v1.41/containers/\(segment)/stop")
            case .restart: (method, path) = ("POST", "/v1.41/containers/\(segment)/restart")
            case .delete(let force): (method, path) = ("DELETE", "/v1.41/containers/\(segment)?force=\(force ? 1 : 0)")
            }
            // Stop waits for the container's grace period before the daemon answers.
            var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 120)
            defer { reader.close() }
            try reader.send(method: method, path: path, body: nil)
            let head = try reader.readHead()
            // 304: already started / already stopped.
            guard head.statusCode != 304 else { return }
            try requireSuccess(reader: &reader, head: head)
        }
    }

    func deleteNetwork(_ id: String) async throws {
        try await deleteResource(id, collection: "networks")
    }

    func createVolume(_ name: String) async throws {
        try await offMain {
            try requireMacker()
            _ = try createVolumeRequest(name)
        }
    }

    private func createVolumeRequest(_ name: String) throws -> DaemonSnapshot.Volume {
        let body = try JSONEncoder().encode(["Name": name])
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
        defer { reader.close() }
        return try decode(exchange(&reader, method: "POST", path: "/v1.41/volumes/create", body: body))
    }

    func volumeFiles(name: String, mountPoint: String) async throws -> VolumeFiles {
        try await offMain {
            try requireMacker()
            return try VolumeFiles(storePath: volumeStorePath(), name: name, mountPoint: mountPoint)
        }
    }

    func exportVolume(_ name: String, destination: URL) async throws {
        try await offMain {
            try requireMacker()
            let source = try unusedVolumeFiles(name, storePath: volumeStorePath())
            try source.export(to: destination)
        }
    }

    func cloneVolume(_ name: String, as newName: String) async throws {
        try await offMain {
            try requireMacker()
            let store = try volumeStorePath()
            let source = try unusedVolumeFiles(name, storePath: store)
            let scratch = FileManager.default.temporaryDirectory.appending(path: "macker-volume-\(UUID())")
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: scratch) }
            let archive = scratch.appending(path: "volume.tar.gz")
            try source.archive(to: archive)

            let created = try createVolumeRequest(newName)
            do {
                let destination = try VolumeFiles(storePath: store, name: created.Name, mountPoint: created.Mountpoint)
                try destination.restoreClone(from: archive)
            } catch {
                // Keep the newly created volume visible; never delete data that may have been added by another client.
                throw RequestError(message: "Could not finish cloning to \(created.Name). The new volume may contain partial data. \(error.localizedDescription)")
            }
        }
    }

    private func volumeStorePath() throws -> String {
        struct Info: Decodable { let DockerRootDir: String }
        let info: Info = try get("/info")
        return info.DockerRootDir
    }

    private func unusedVolumeFiles(_ name: String, storePath: String) throws -> VolumeFiles {
        let segment = name.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
        let volume: DaemonSnapshot.Volume = try get("/v1.41/volumes/\(segment)", timeoutSeconds: 15)
        guard volume.UsageData?.RefCount == 0 else {
            throw RequestError(message: "Detach any containers from this volume before exporting or cloning it.")
        }
        return try VolumeFiles(storePath: storePath, name: volume.Name, mountPoint: volume.Mountpoint)
    }

    func deleteVolume(_ name: String) async throws {
        try await deleteResource(name, collection: "volumes")
    }

    private func deleteResource(_ id: String, collection: String) async throws {
        try await offMain {
            try requireMacker()
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
            defer { reader.close() }
            try reader.send(method: "DELETE", path: "/v1.41/\(collection)/\(segment)", body: nil)
            let head = try reader.readHead()
            try requireSuccess(reader: &reader, head: head)
        }
    }

    struct LogLine: Identifiable, Sendable {
        let id: Int
        let text: String
        let isError: Bool
    }

    /// Inspect hostname. The container list does not include Config.Hostname.
    func containerHostname(_ id: String) async throws -> String {
        try await offMain {
            try requireMacker()
            struct Inspect: Decodable {
                struct Config: Decodable { let Hostname: String? }
                let Config: Config
            }
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            let inspect: Inspect = try get("/v1.41/containers/\(segment)/json")
            return inspect.Config.Hostname ?? ""
        }
    }

    /// Recent stdout/stderr without following. API 1.44 so non-TTY output is labeled as multiplexed.
    func containerLogs(_ id: String, tail: Int) async throws -> [LogLine] {
        try await offMain {
            try requireMacker()
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
            defer { reader.close() }
            try reader.send(method: "GET", path: "/v1.44/containers/\(segment)/logs?stdout=1&stderr=1&tail=\(tail)", body: nil)
            let head = try reader.readHead()
            try requireSuccess(reader: &reader, head: head)
            let body = try reader.readBody(status: head.statusCode, headers: head.headers)
            let multiplexed = head.headers["content-type"]?.contains("multiplexed") == true
            return Self.logLines(body, multiplexed: multiplexed)
        }
    }

    static func logLines(_ body: Data, multiplexed: Bool) -> [LogLine] {
        var chunks: [(Data, Bool)] = []
        if multiplexed {
            let bytes = [UInt8](body)
            var offset = 0
            while offset + 8 <= bytes.count {
                let length = Int(bytes[offset + 4]) << 24 | Int(bytes[offset + 5]) << 16
                    | Int(bytes[offset + 6]) << 8 | Int(bytes[offset + 7])
                let start = offset + 8
                let end = min(bytes.count, start + length)
                chunks.append((Data(bytes[start..<end]), bytes[offset] == 2))
                offset = end
            }
        } else {
            chunks = [(body, false)]
        }
        var lines: [LogLine] = []
        var pending = ""
        var pendingIsError = false
        for (data, isError) in chunks {
            let text = pending + String(decoding: data, as: UTF8.self)
            var parts = text.components(separatedBy: "\n")
            pending = parts.removeLast()
            pendingIsError = isError
            for part in parts {
                lines.append(LogLine(id: lines.count, text: part.hasSuffix("\r") ? String(part.dropLast()) : part, isError: isError))
            }
        }
        if !pending.isEmpty {
            lines.append(LogLine(id: lines.count, text: pending, isError: pendingIsError))
        }
        return lines
    }

    struct ContainerStats: Sendable {
        let cpuPercent: Double
        let memoryUsage: UInt64
        let memoryLimit: UInt64
        let networkRx: UInt64
        let networkTx: UInt64
        let diskRead: UInt64
        let diskWrite: UInt64
        let pids: Int

        func withDisk(read: UInt64, write: UInt64) -> ContainerStats {
            ContainerStats(
                cpuPercent: cpuPercent,
                memoryUsage: memoryUsage,
                memoryLimit: memoryLimit,
                networkRx: networkRx,
                networkTx: networkTx,
                diskRead: read,
                diskWrite: write,
                pids: pids
            )
        }
    }

    /// One-shot stats. The daemon fills `precpu_stats` from its previous sample.
    func containerStats(_ id: String) async throws -> ContainerStats {
        try await offMain {
            try requireMacker()
            let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
            let raw: StatsPayload = try get("/v1.41/containers/\(segment)/stats?stream=0", timeoutSeconds: 15)
            var snapshot = raw.snapshot
            if raw.blkio_stats == nil, let disk = guestDiskIO(id) {
                snapshot = snapshot.withDisk(read: disk.read, write: disk.write)
            }
            return snapshot
        }
    }

    struct ContainerFile: Identifiable, Hashable, Sendable {
        let name: String
        let path: String
        let isDirectory: Bool
        let isSymlink: Bool
        let size: Int64
        let mode: String
        var id: String { path }
    }

    /// Lists one directory with `ls`. Recursive `GET /archive` of `/` can be hundreds of megabytes.
    func listContainerDirectory(_ id: String, path: String) async throws -> [ContainerFile] {
        try await offMain {
            try requireMacker()
            let directory = path.hasSuffix("/") ? path : path + "/"
            let output = try execOutput(container: id, command: ["ls", "-laA", "--", directory])
            if output.exitCode != 0 {
                let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw RequestError(message: message.isEmpty ? "Unable to list \(path)." : message)
            }
            return Self.parseLS(output.stdout, directory: path)
        }
    }

    /// Streams a regular file from `GET /archive` into memory, aborting immediately if it exceeds `limit`.
    func readContainerFile(_ id: String, path: String, limit: Int? = nil) async throws -> Data {
        try await offMain {
            try requireMacker()
            var result = Data()
            try streamContainerFile(id, path: path, limit: limit) { chunk in
                result.append(chunk)
            }
            return result
        }
    }

    /// Streams a regular file from `GET /archive` directly to a local file via an atomic temporary file.
    func downloadContainerFile(_ id: String, path: String, to destination: URL) async throws {
        try await offMain {
            try requireMacker()
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = parent.appendingPathComponent(".macker-download-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: staging.path, contents: nil)
            do {
                let handle = try FileHandle(forWritingTo: staging)
                do {
                    try streamContainerFile(id, path: path, limit: nil) { chunk in
                        try handle.write(contentsOf: chunk)
                    }
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
        }
    }

    private func streamContainerFile(
        _ id: String,
        path: String,
        limit: Int?,
        onData: @escaping (Data) throws -> Void
    ) throws {
        let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
        let encodedPath = Self.queryEscape(path)
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: limit == nil ? 300 : 30)
        defer { reader.close() }
        try reader.send(method: "GET", path: "/v1.41/containers/\(segment)/archive?path=\(encodedPath)", body: nil)
        let head = try reader.readHead()
        try requireSuccess(reader: &reader, head: head)
        let preferredName = (path as NSString).lastPathComponent
        let extractor = StreamingTarFileExtractor(preferredName: preferredName, limit: limit, onData: onData)
        try reader.readBodyStreaming(status: head.statusCode, headers: head.headers) { chunk in
            try extractor.ingest(chunk)
        }
        guard extractor.found else {
            throw RequestError(message: "Archive did not contain \(preferredName).")
        }
    }

    /// Interactive `/bin/sh`, falling back to `/bin/bash` only when `/bin/sh` is missing.
    func openContainerShell(_ id: String) async throws -> ContainerShellSession {
        try await offMain {
            try requireMacker()
            do {
                return try ContainerShellSession.connect(socketPath: socketPath, containerID: id, command: ["/bin/sh"])
            } catch {
                let lower = error.localizedDescription.lowercased()
                guard lower.contains("no such file") || lower.contains("not found") || lower.contains("executable file") else {
                    throw error
                }
                return try ContainerShellSession.connect(socketPath: socketPath, containerID: id, command: ["/bin/bash"])
            }
        }
    }

    private struct StatsPayload: Decodable {
        struct CPU: Decodable {
            struct Usage: Decodable { let total_usage: UInt64 }
            let cpu_usage: Usage
            let system_cpu_usage: UInt64?
            let online_cpus: Int?
        }
        struct Memory: Decodable {
            let usage: UInt64
            let limit: UInt64
        }
        struct Network: Decodable {
            let rx_bytes: UInt64
            let tx_bytes: UInt64
        }
        struct PIDs: Decodable { let current: Int }
        struct Blkio: Decodable {
            struct Entry: Decodable {
                let op: String
                let value: UInt64
            }
            let io_service_bytes_recursive: [Entry]?
        }

        let cpu_stats: CPU
        let precpu_stats: CPU
        let memory_stats: Memory
        let networks: [String: Network]?
        let blkio_stats: Blkio?
        let pids_stats: PIDs?

        var snapshot: ContainerStats {
            let cpuDelta = Double(cpu_stats.cpu_usage.total_usage) - Double(precpu_stats.cpu_usage.total_usage)
            let systemDelta = Double(cpu_stats.system_cpu_usage ?? 0) - Double(precpu_stats.system_cpu_usage ?? 0)
            let cpus = Double(max(cpu_stats.online_cpus ?? 1, 1))
            let cpu = systemDelta > 0 ? cpuDelta / systemDelta * cpus * 100 : 0
            let rx = networks?.values.reduce(UInt64(0)) { $0 + $1.rx_bytes } ?? 0
            let tx = networks?.values.reduce(UInt64(0)) { $0 + $1.tx_bytes } ?? 0
            let disk = (blkio_stats?.io_service_bytes_recursive ?? []).reduce(into: (read: UInt64(0), write: UInt64(0))) { sum, entry in
                switch entry.op.lowercased() {
                case "read": sum.read &+= entry.value
                case "write": sum.write &+= entry.value
                default: break
                }
            }
            return ContainerStats(
                cpuPercent: cpu,
                memoryUsage: memory_stats.usage,
                memoryLimit: max(memory_stats.limit, 1),
                networkRx: rx,
                networkTx: tx,
                diskRead: disk.read,
                diskWrite: disk.write,
                pids: pids_stats?.current ?? 0
            )
        }
    }

    /// Older daemons omit `blkio_stats`; read the same guest counters Stats will use after an update.
    /// Throttled to avoid spawning an `exec` process on every 1s stats tick.
    private func guestDiskIO(_ id: String) -> (read: UInt64, write: UInt64)? {
        let now = ContinuousClock.now
        if let cached = guestDiskIOCache.withLock({ $0[id] }),
           cached.sampledAt.duration(to: now) < Self.guestDiskIOInterval
        {
            return cached.counters
        }
        let sampled = sampleGuestDiskIO(id)
        guestDiskIOCache.withLock { cache in
            if cache.count > 64 {
                cache = cache.filter { $0.value.sampledAt.duration(to: now) < .seconds(60) }
            }
            cache[id] = DiskIOCacheEntry(sampledAt: now, counters: sampled)
        }
        return sampled
    }

    private func sampleGuestDiskIO(_ id: String) -> (read: UInt64, write: UInt64)? {
        guard let output = try? execOutput(container: id, command: ["cat", "/sys/fs/cgroup/io.stat"]),
              output.exitCode == 0
        else { return nil }
        var read: UInt64 = 0
        var write: UInt64 = 0
        var found = false
        for line in output.stdout.split(whereSeparator: \.isNewline) {
            for field in line.split(whereSeparator: \.isWhitespace) {
                if field.hasPrefix("rbytes="), let value = UInt64(field.dropFirst(7)) {
                    read &+= value
                    found = true
                } else if field.hasPrefix("wbytes="), let value = UInt64(field.dropFirst(7)) {
                    write &+= value
                    found = true
                }
            }
        }
        return found ? (read, write) : nil
    }

    private struct ExecCreated: Decodable { let Id: String }
    private struct ExecInspect: Decodable { let ExitCode: Int? }

    private func execOutput(container id: String, command: [String]) throws -> (stdout: String, stderr: String, exitCode: Int) {
        let segment = id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
        let createdBody = try JSONSerialization.data(withJSONObject: [
            "AttachStdin": false,
            "AttachStdout": true,
            "AttachStderr": true,
            "Tty": false,
            "Cmd": command,
        ])
        var createReader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 15)
        defer { createReader.close() }
        try createReader.send(method: "POST", path: "/v1.44/containers/\(segment)/exec", body: createdBody)
        let createHead = try createReader.readHead()
        let created: ExecCreated = try decode((createHead.statusCode, try createReader.readBody(status: createHead.statusCode, headers: createHead.headers)))

        let execSegment = created.Id.addingPercentEncoding(withAllowedCharacters: Self.encodedValue) ?? ""
        let startBody = try JSONSerialization.data(withJSONObject: ["Detach": false, "Tty": false])
        var startReader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 20)
        defer { startReader.close() }
        try startReader.send(method: "POST", path: "/v1.44/exec/\(execSegment)/start", body: startBody)
        let startHead = try startReader.readHead()
        try requireSuccess(reader: &startReader, head: startHead)
        let body = try startReader.readBody(status: startHead.statusCode, headers: startHead.headers)
        let multiplexed = startHead.headers["content-type"]?.contains("multiplexed") == true
        let streams = Self.splitStreams(body, multiplexed: multiplexed)

        let inspect: ExecInspect = try get("/v1.44/exec/\(execSegment)/json")
        return (streams.stdout, streams.stderr, inspect.ExitCode ?? 0)
    }

    static func splitStreams(_ body: Data, multiplexed: Bool) -> (stdout: String, stderr: String) {
        guard multiplexed else {
            return (String(decoding: body, as: UTF8.self), "")
        }
        var stdout = Data()
        var stderr = Data()
        let bytes = [UInt8](body)
        var offset = 0
        while offset + 8 <= bytes.count {
            let length = Int(bytes[offset + 4]) << 24 | Int(bytes[offset + 5]) << 16
                | Int(bytes[offset + 6]) << 8 | Int(bytes[offset + 7])
            let start = offset + 8
            let end = min(bytes.count, start + length)
            let chunk = Data(bytes[start..<end])
            if bytes[offset] == 2 { stderr.append(chunk) } else { stdout.append(chunk) }
            offset = end
        }
        return (String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self))
    }

    static func parseLS(_ text: String, directory: String) -> [ContainerFile] {
        // Accept optional SELinux/ACL suffix (., +, @) and both 3-token ("Jan 1 12:00") and 2-token ISO ("2026-01-01 12:00") timestamps.
        let pattern = #"^([bcdlps\-])(.{9})[.+@]?\s+\d+\s+\S+\s+\S+\s+(\d+)\s+(?:\S+\s+\S+\s+\S+|\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?)\s+(.+)$"#
        let regex = try? NSRegularExpression(pattern: pattern)
        var files: [ContainerFile] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw)
            if line.hasPrefix("total ") { continue }
            guard let regex,
                  let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let kindRange = Range(match.range(at: 1), in: line),
                  let modeRange = Range(match.range(at: 2), in: line),
                  let sizeRange = Range(match.range(at: 3), in: line),
                  let nameRange = Range(match.range(at: 4), in: line)
            else { continue }
            let kind = line[kindRange]
            var name = String(line[nameRange])
            if let arrow = name.range(of: " -> ") {
                name = String(name[..<arrow.lowerBound])
            }
            if name == "." || name == ".." { continue }
            let path = directory == "/" ? "/\(name)" : "\(directory)/\(name)"
            files.append(
                ContainerFile(
                    name: name,
                    path: path,
                    isDirectory: kind == "d",
                    isSymlink: kind == "l",
                    size: Int64(line[sizeRange]) ?? 0,
                    mode: String(kind) + line[modeRange]
                )
            )
        }
        return files.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// bsdtar on the daemon host prefixes AppleDouble and PAX headers; keep the real file.
    static func regularFile(inTar tar: Data, preferredName: String) throws -> Data {
        var result = Data()
        let extractor = StreamingTarFileExtractor(preferredName: preferredName, limit: nil) { chunk in
            result.append(chunk)
        }
        try extractor.ingest(tar)
        guard extractor.found else {
            throw RequestError(message: "Archive did not contain \(preferredName).")
        }
        return result
    }

    private final class StreamingTarFileExtractor {
        private enum State {
            case header
            case payload(remaining: Int64, padding: Int64, capture: CaptureMode)
            case done
        }

        private enum CaptureMode {
            case skip
            case pax
            case longName
            case target
        }

        private let preferredName: String
        private let limit: Int?
        private let onData: (Data) throws -> Void
        private var buffer = Data()
        private var state: State = .header
        private var metaPayload = Data()
        private var paxPath: String?
        private var longName: String?
        private(set) var found = false

        init(preferredName: String, limit: Int?, onData: @escaping (Data) throws -> Void) {
            self.preferredName = preferredName
            self.limit = limit
            self.onData = onData
        }

        func ingest(_ chunk: Data) throws {
            if case .done = state { return }
            buffer.append(chunk)
            while true {
                switch state {
                case .done:
                    buffer.removeAll(keepingCapacity: false)
                    return

                case .header:
                    guard buffer.count >= 512 else { return }
                    let header = Array(buffer.prefix(512))
                    buffer.removeFirst(512)
                    if header.allSatisfy({ $0 == 0 }) {
                        state = .done
                        return
                    }
                    let size = try DesktopDaemonClient.tarOctalChecked(header, start: 124, length: 12)
                    let rem = size % 512
                    let padding = rem == 0 ? 0 : (512 - rem)
                    let type = header[156]

                    var name = DesktopDaemonClient.tarString(header, start: 0, length: 100)
                    let prefix = DesktopDaemonClient.tarString(header, start: 345, length: 155)
                    if !prefix.isEmpty { name = prefix + "/" + name }

                    if type == UInt8(ascii: "x") || type == UInt8(ascii: "g") {
                        metaPayload.removeAll(keepingCapacity: true)
                        state = .payload(remaining: size, padding: padding, capture: .pax)
                        continue
                    }
                    if type == UInt8(ascii: "L") {
                        metaPayload.removeAll(keepingCapacity: true)
                        state = .payload(remaining: size, padding: padding, capture: .longName)
                        continue
                    }

                    let resolved = longName ?? paxPath ?? name
                    longName = nil
                    paxPath = nil
                    let leaf = (resolved as NSString).lastPathComponent
                    let isMetadata = leaf.hasPrefix("._") || resolved.contains("/PaxHeader/") || resolved.hasPrefix("PaxHeader/")
                    let isRegular = type == 0 || type == UInt8(ascii: "0") || type == UInt8(ascii: "7")
                    let matches = !isMetadata && isRegular
                        && (preferredName.isEmpty || leaf == preferredName || resolved.hasSuffix("/" + preferredName))
                    if matches {
                        if let limit, size > Int64(limit) {
                            throw RequestError(message: "File is larger than \(limit) bytes.")
                        }
                        found = true
                        if size == 0 {
                            state = .done
                            return
                        }
                        state = .payload(remaining: size, padding: padding, capture: .target)
                    } else {
                        state = .payload(remaining: size, padding: padding, capture: .skip)
                    }

                case .payload(var remaining, var padding, let capture):
                    if remaining > 0 {
                        guard !buffer.isEmpty else { return }
                        let take = Int(min(Int64(buffer.count), remaining))
                        let slice = buffer.prefix(take)
                        buffer.removeFirst(take)
                        remaining -= Int64(take)
                        switch capture {
                        case .skip:
                            break
                        case .pax, .longName:
                            if metaPayload.count + take <= 1024 * 1024 {
                                metaPayload.append(slice)
                            }
                        case .target:
                            try onData(Data(slice))
                        }
                        if remaining > 0 {
                            state = .payload(remaining: remaining, padding: padding, capture: capture)
                            return
                        }
                        switch capture {
                        case .pax:
                            paxPath = DesktopDaemonClient.paxValue(metaPayload, key: "path") ?? paxPath
                            metaPayload.removeAll(keepingCapacity: false)
                        case .longName:
                            longName = String(decoding: metaPayload, as: UTF8.self).trimmingCharacters(in: .controlCharacters)
                            metaPayload.removeAll(keepingCapacity: false)
                        case .target:
                            state = .done
                            return
                        case .skip:
                            break
                        }
                    }
                    if padding > 0 {
                        guard !buffer.isEmpty else {
                            state = .payload(remaining: 0, padding: padding, capture: .skip)
                            return
                        }
                        let drop = Int(min(Int64(buffer.count), padding))
                        buffer.removeFirst(drop)
                        padding -= Int64(drop)
                        if padding > 0 {
                            state = .payload(remaining: 0, padding: padding, capture: .skip)
                            return
                        }
                    }
                    state = .header
                }
            }
        }
    }

    private static func tarString(_ header: [UInt8], start: Int, length: Int) -> String {
        let slice = header[start..<(start + length)]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: slice[..<end], as: UTF8.self)
    }

    private static func tarOctalChecked(_ header: [UInt8], start: Int, length: Int) throws -> Int64 {
        let text = tarString(header, start: start, length: length).trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return 0 }
        guard !text.hasPrefix("-"), let value = Int64(text, radix: 8), value >= 0 else {
            throw RequestError(message: "Invalid tar header size.")
        }
        return value
    }

    private static func paxValue(_ payload: Data, key: String) -> String? {
        let text = String(decoding: payload, as: UTF8.self)
        for line in text.split(separator: "\n") {
            guard let space = line.firstIndex(of: " ") else { continue }
            let record = line[line.index(after: space)...]
            guard let eq = record.firstIndex(of: "=") else { continue }
            if record[..<eq] == key { return String(record[record.index(after: eq)...]) }
        }
        return nil
    }

    private static func queryEscape(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static let encodedValue = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    private static func path(_ path: String, _ arguments: [(String, String?)]) -> String {
        let parameters = arguments.compactMap { name, value -> String? in
            guard let value, let encoded = value.addingPercentEncoding(withAllowedCharacters: encodedValue) else { return nil }
            return "\(name)=\(encoded)"
        }
        return "/v1.41\(path)?\(parameters.joined(separator: "&"))"
    }

    private func requireSuccess(reader: inout HTTPReader, head: (statusCode: Int, headers: [String: String])) throws {
        guard !(200..<300).contains(head.statusCode) else { return }
        let body = try reader.readBody(status: head.statusCode, headers: head.headers)
        let message = (try? JSONDecoder().decode(APIError.self, from: body))?.message
        throw RequestError(message: message ?? "Daemon request failed (HTTP \(head.statusCode)).")
    }

    private func transferImage(
        path: String, archive: URL? = nil, onProgress: (ImageProgress) -> Void
    ) throws {
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 300)
        defer { reader.close() }
        if let archive {
            try reader.send(method: "POST", path: path, bodyFile: archive, contentType: "application/x-tar")
        } else {
            try reader.send(method: "POST", path: path, body: nil)
        }
        let head = try reader.readHead()
        try requireSuccess(reader: &reader, head: head)

        let decoder = JSONDecoder()
        var errorMessage: String?
        var lastProgress = Date.distantPast
        var lastMessage: String?
        try reader.readBodyLines(status: head.statusCode, headers: head.headers) { line in
            guard let decoded = try? decoder.decode(ProgressLine.self, from: Data(line.utf8)) else { return }
            if let error = decoded.error { errorMessage = error }
            guard let message = decoded.status ?? decoded.stream?.trimmingCharacters(in: .newlines),
                message != lastMessage || Date().timeIntervalSince(lastProgress) >= 0.15 else { return }
            let fraction = decoded.progressDetail.flatMap { detail in
                detail.total > 0 ? min(1, max(0, Double(detail.current) / Double(detail.total))) : nil
            }
            lastProgress = Date()
            lastMessage = message
            onProgress(ImageProgress(message: message, fraction: fraction))
        }
        if let errorMessage { throw RequestError(message: errorMessage) }
    }

    private func exportImage(references: [String], platform: String?, destination: URL) throws {
        let path = Self.path("/images/get", references.map { ("names", Optional($0)) } + [("platform", platform)])
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: 300)
        defer { reader.close() }
        try reader.send(method: "GET", path: path, body: nil)
        let head = try reader.readHead()
        try requireSuccess(reader: &reader, head: head)
        // Publish the completed archive atomically; do not overwrite a good file on transfer failure.
        let temporary = destination.deletingLastPathComponent().appending(path: ".macker-\(UUID()).tar")
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw RequestError(message: "Unable to write the export archive.")
        }
        let file = try FileHandle(forWritingTo: temporary)
        defer { try? file.close() }
        try reader.readBodyStreaming(status: head.statusCode, headers: head.headers) { try file.write(contentsOf: $0) }
        try file.close()
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    private func get<Value: Decodable>(_ path: String, timeoutSeconds: Int = 3) throws -> Value {
        try decode(response(path, timeoutSeconds: timeoutSeconds))
    }

    /// POST that accepts 2xx, including HTTP 204 with an empty body (no JSON decode).
    private func postOK(_ path: String, timeoutSeconds: Int) throws {
        let response = try request(method: "POST", path: path, timeoutSeconds: timeoutSeconds)
        guard (200..<300).contains(response.statusCode) else {
            let message = (try? JSONDecoder().decode(APIError.self, from: response.body))?.message
            throw RequestError(message: Self.k3sErrorMessage(message ?? "Daemon request failed (HTTP \(response.statusCode))."))
        }
    }

    /// Map daemon/transport failures into short UI copy (no raw socket dumps).
    private static func k3sErrorMessage(_ message: String) -> String {
        let lower = message.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") {
            return "The Kubernetes request timed out. Check daemon logs; the node may still be changing."
        }
        if lower.contains("k3s kernel") || lower.contains("vmlinux-k3s") {
            return "The dedicated K3s kernel is missing. Install a package that includes vmlinux-k3s, or set MACKER_K3S_KERNEL."
        }
        if lower.contains("lifecycle change") || lower.contains("in progress") {
            return "A Kubernetes lifecycle change is already in progress. Wait and try again."
        }
        return message
    }

    private func request(method: String, path: String, timeoutSeconds: Int) throws -> (statusCode: Int, body: Data) {
        var reader = try HTTPReader(socketPath: socketPath, timeoutSeconds: timeoutSeconds)
        defer { reader.close() }
        return try exchange(&reader, method: method, path: path)
    }

    private func exchange(
        _ reader: inout HTTPReader, method: String, path: String, body: Data? = nil, closeConnection: Bool = true
    ) throws -> (statusCode: Int, body: Data) {
        try reader.send(method: method, path: path, body: body, closeConnection: closeConnection)
        let head = try reader.readHead()
        return (head.statusCode, try reader.readBody(status: head.statusCode, headers: head.headers))
    }

    /// Timed GET used only by `probeVersion` / `resourceSnapshot`. Logs failures; one info on recovery.
    private func resourceGet<Value: Decodable>(route: String, path: String) throws -> Value {
        let started = DispatchTime.now()
        let elapsedMs = { Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000) }
        let httpResponse: (statusCode: Int, body: Data)
        do {
            httpResponse = try response(path, timeoutSeconds: Self.resourceTimeoutSeconds)
        } catch {
            logResourceRefreshFailure(
                route: route,
                durationMs: elapsedMs(),
                error: error,
                httpStatus: nil,
                decodeType: nil
            )
            throw error
        }
        do {
            let value: Value = try decode(httpResponse)
            noteResourceRefreshSuccess(route: route)
            return value
        } catch {
            logResourceRefreshFailure(
                route: route,
                durationMs: elapsedMs(),
                error: error,
                httpStatus: httpResponse.statusCode,
                decodeType: Value.self
            )
            throw error
        }
    }

    private func response(_ path: String, timeoutSeconds: Int = 3) throws -> (statusCode: Int, body: Data) {
        try request(method: "GET", path: path, timeoutSeconds: timeoutSeconds)
    }

    private func decode<Value: Decodable>(_ response: (statusCode: Int, body: Data)) throws -> Value {
        let decoder = JSONDecoder()
        guard (200..<300).contains(response.statusCode) else {
            let message = (try? decoder.decode(APIError.self, from: response.body))?.message
            throw RequestError(message: message ?? "Daemon request failed (HTTP \(response.statusCode)).")
        }
        return try decoder.decode(Value.self, from: response.body)
    }

    private func noteResourceRefreshSuccess(route: String) {
        let wasFailed = resourceRefreshFailedRoutes.withLock { $0.remove(route) != nil }
        guard wasFailed else { return }
        Self.resourceRefreshLog.info("route=\(route, privacy: .public) recovered")
    }

    private func logResourceRefreshFailure(
        route: String,
        durationMs: Int,
        error: Error,
        httpStatus: Int?,
        decodeType: (any Decodable.Type)?
    ) {
        resourceRefreshFailedRoutes.withLock { $0.insert(route) }

        let kind: String
        var status = httpStatus
        var fieldPath: String?
        var typeName: String?

        if error is RequestError, let httpStatus {
            kind = "http"
            status = httpStatus
        } else if let decoding = error as? DecodingError {
            kind = "decode"
            typeName = decodeType.map { String(describing: $0) }
            fieldPath = Self.safeCodingPath(decoding)
        } else if let unix = error as? UnixHTTPError {
            let description = unix.errorDescription ?? ""
            if description.contains("timed out") {
                kind = "timeout"
            } else if description.contains("connection closed") {
                kind = "eof"
            } else {
                kind = "transport"
            }
            status = nil
        } else {
            kind = "transport"
            status = nil
        }

        let statusText = status.map(String.init) ?? "-"
        let decodeText = typeName ?? "-"
        let fieldText = fieldPath ?? "-"
        Self.resourceRefreshLog.error(
            "route=\(route, privacy: .public) duration_ms=\(durationMs, privacy: .public) kind=\(kind, privacy: .public) http=\(statusText, privacy: .public) decode=\(decodeText, privacy: .public) field=\(fieldText, privacy: .public)"
        )
    }

    private static func safeCodingPath(_ error: DecodingError) -> String {
        let path: [CodingKey]
        switch error {
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            path = context.codingPath
        case .keyNotFound(let key, let context):
            path = context.codingPath + [key]
        @unknown default:
            return "?"
        }
        guard !path.isEmpty else { return "." }
        return path.map { key in
            if let index = key.intValue { return "[\(index)]" }
            let name = key.stringValue
            return resourceRefreshCodingKeys.contains(name) ? name : "?"
        }.joined(separator: ".")
    }
}
