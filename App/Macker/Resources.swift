import Foundation
import MackerTransport

enum ResourceSection: String, CaseIterable, Identifiable {
    case docker
    case kubernetes

    var id: Self { self }

    var title: String {
        switch self {
        case .docker: "Docker"
        case .kubernetes: "Kubernetes"
        }
    }

    var kinds: [ResourceKind] {
        switch self {
        case .docker: [.containers, .images, .builds, .networks, .volumes]
        case .kubernetes: [.pods, .services]
        }
    }
}

enum ResourceKind: String, CaseIterable, Identifiable {
    case containers, images, builds, networks, volumes
    case pods, services

    var id: Self { self }
    var title: String { rawValue.capitalized }
    var columnTitle: String { self == .images ? "Repository / Tag" : "Name" }
    var secondColumn: String {
        switch self {
        case .containers: "Image"
        case .images: "Size"
        case .builds: "Status"
        case .networks, .volumes: "Driver"
        case .pods: "Namespace"
        case .services: "Type"
        }
    }

    var thirdColumn: String {
        switch self {
        case .containers: "Status"
        case .images: "Image ID"
        case .builds: "Created"
        case .networks: "Subnets"
        case .volumes: "Mount Point"
        case .pods: "Status"
        case .services: "Cluster IP"
        }
    }

    var symbol: String {
        switch self {
        case .containers: "shippingbox"
        case .images: "doc.zipper"
        case .builds: "hammer"
        case .networks: "network"
        case .volumes: "externaldrive"
        case .pods: "helm"
        case .services: "point.3.connected.trianglepath.dotted"
        }
    }

    /// Pods / Services — separate from Docker snapshot rows.
    var isKubernetes: Bool {
        switch self {
        case .pods, .services: true
        default: false
        }
    }
}

struct ResourceRow: Identifiable {
    let id: String
    let name: String
    /// Sort / search column: image, driver, etc.
    let secondary: String
    /// Sort / search column: full status, all subnets, mount point, etc.
    let tertiary: String
    /// Visible second line in the inset list.
    let subtitle: String
    /// Short trailing status (e.g. container State); omit when not meaningful.
    let trailingStatus: String?
    let listSymbol: String?
    let details: [Detail]
    var isRunning = false
    /// Compose project for containers; nil for standalone resources.
    var group: String?
    /// Published ports for containers; empty for other resources.
    var ports: [PublishedPort] = []
    var volumeInfo: VolumeInfo?

    struct VolumeInfo {
        let size: Int64?
        let created: Date?
        let isInUse: Bool
    }

    struct Detail: Identifiable {
        let label: String
        let value: String
        var clipboardValue: String? = nil
        var id: String { "\(label)\u{1e}\(value)" }
    }

    /// Right-column grouping. Empty title means the section has no heading.
    struct DetailSection: Identifiable {
        let title: String
        let details: [Detail]
        var id: String { title.isEmpty ? details.first?.label ?? title : title }
    }

    struct PublishedPort: Hashable, Identifiable {
        let hostIP: String
        let hostPort: Int
        let containerPort: Int
        let proto: String

        var id: String { "\(hostIP):\(hostPort)/\(proto)->\(containerPort)" }
        var isTCP: Bool { proto.lowercased() == "tcp" }

        /// Browser URL for a published TCP port. Wildcard binds open on loopback.
        var browseURL: URL? {
            guard isTCP, hostPort > 0 else { return nil }
            let host: String
            if hostIP.isEmpty || hostIP == "0.0.0.0" || hostIP == "::" {
                host = "127.0.0.1"
            } else if hostIP.contains(":") {
                host = "[\(hostIP)]"
            } else {
                host = hostIP
            }
            return URL(string: "http://\(host):\(hostPort)")
        }
    }

    var isBuiltInNetwork: Bool { ["bridge", "host", "none"].contains(name) }

    var browseURLs: [URL] {
        // Keep one URL per host port; dual-stack publishes can repeat the same mapping.
        var seen = Set<Int>()
        return ports.compactMap { port in
            guard let url = port.browseURL, seen.insert(port.hostPort).inserted else { return nil }
            return url
        }
    }

    var detailSections: [DetailSection] {
        detailSectionsOverride ?? [DetailSection(title: "", details: details)]
    }

    private var detailSectionsOverride: [DetailSection]?

    /// Hostname comes from inspect, which the list snapshot does not include.
    func insertingHostname(_ hostname: String?) -> ResourceRow {
        guard isRunning, let hostname, !hostname.isEmpty else { return self }
        var sections = detailSections
        let host = Detail(label: "Host", value: hostname)
        if let index = sections.firstIndex(where: { $0.title == "Network" }) {
            var details = sections[index].details
            if !details.contains(where: { $0.label == "Host" }) {
                details.insert(host, at: 0)
            }
            sections[index] = DetailSection(title: "Network", details: details)
        } else {
            let network = DetailSection(title: "Network", details: [host])
            if let ports = sections.firstIndex(where: { $0.title == "Port Forwards" }) {
                sections.insert(network, at: ports)
            } else {
                sections.append(network)
            }
        }
        return ResourceRow(
            id: id, name: name, secondary: secondary, tertiary: tertiary,
            subtitle: subtitle, trailingStatus: trailingStatus, listSymbol: listSymbol,
            details: details + [host], isRunning: isRunning,
            group: group, ports: ports, sections: sections
        )
    }

    init(
        id: String,
        name: String,
        secondary: String,
        tertiary: String,
        subtitle: String? = nil,
        trailingStatus: String? = nil,
        listSymbol: String? = nil,
        details: [Detail],
        isRunning: Bool = false,
        group: String? = nil,
        ports: [PublishedPort] = [],
        sections: [DetailSection]? = nil,
        volumeInfo: VolumeInfo? = nil
    ) {
        self.id = id
        self.name = name
        self.secondary = secondary
        self.tertiary = tertiary
        self.subtitle = subtitle ?? [secondary, tertiary].filter { !$0.isEmpty }.joined(separator: " · ")
        self.trailingStatus = trailingStatus
        self.listSymbol = listSymbol
        self.details = details
        self.isRunning = isRunning
        self.group = group
        self.ports = ports
        self.detailSectionsOverride = sections
        self.volumeInfo = volumeInfo
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        var fields = [name, secondary, tertiary, id, subtitle]
        if let trailingStatus { fields.append(trailingStatus) }
        if let group { fields.append(group) }
        fields.append(contentsOf: details.map(\.value))
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

nonisolated struct DaemonSnapshot: Sendable {
    let version: String
    let runtimePlatform: String?
    let containers: [Container]
    let images: [Image]
    let networks: [Network]
    let volumes: [Volume]

    struct Container: Decodable, Sendable {
        let Id: String
        let Names: [String]
        let Image: String
        let ImageID: String?
        let State: String
        let Status: String
        let Ports: [Port]?
        let Labels: [String: String]?
        let HostConfig: HostConfig?
        let NetworkSettings: NetworkSettings?
        let Mounts: [Mount]?

        var displayName: String { String(Names.first?.trimmingPrefix("/") ?? Id.prefix(12)) }

        struct Mount: Decodable, Sendable {
            let `Type`: String
            let Name: String?
        }

        var composeProject: String? {
            Labels?["com.docker.compose.project"].flatMap { $0.isEmpty ? nil : $0 }
        }

        struct HostConfig: Decodable, Sendable {
            let NetworkMode: String?
        }

        struct NetworkSettings: Decodable, Sendable {
            let Networks: [String: Endpoint]?
        }

        struct Endpoint: Decodable, Sendable {
            let IPAddress: String?
            let GlobalIPv6Address: String?
            let Gateway: String?
        }

        struct Port: Decodable, Sendable {
            let IP: String?
            let PrivatePort: Int
            let PublicPort: Int?
            let `Type`: String
        }
    }

    struct Image: Decodable, Sendable {
        let Id: String
        let RepoTags: [String]?
        let Size: Int64
        let Created: Int64?
        let Containers: Int?
        let Platform: String?
        let Platforms: [String]?
    }

    struct Network: Decodable, Sendable {
        let Id: String
        let Name: String
        let Created: String?
        let Driver: String
        let EnableIPv6: Bool
        let Internal: Bool
        let IPAM: IPAMConfig

        var listSymbol: String? {
            if Driver == "none" { return "network.slash" }
            if Internal { return "lock.shield" }
            switch Driver {
            case "bridge": return "point.3.filled.connected.trianglepath.dotted"
            case "host": return "desktopcomputer"
            default: return nil
            }
        }

        struct IPAMConfig: Decodable, Sendable {
            let Config: [Subnet]?
        }

        struct Subnet: Decodable, Sendable {
            let Subnet: String
            let Gateway: String
        }
    }

    struct Volume: Decodable, Sendable {
        let Name: String
        let Driver: String
        let Mountpoint: String
        let CreatedAt: String?
        let UsageData: Usage?

        struct Usage: Decodable, Sendable {
            let Size: Int64
            let RefCount: Int64
        }
    }
}

extension DaemonSnapshot {
    @MainActor func rows(for kind: ResourceKind) -> [ResourceRow] {
        switch kind {
        case .containers:
            containers.map { container in
                let name = container.displayName
                let published = Self.publishedPorts(container.Ports)
                let image = Self.imageDisplay(reference: container.Image, imageID: container.ImageID, images: images)
                let portSummary = Self.compactPortSummary(container.Ports)
                let subtitle = portSummary.map { "\(image) · \($0)" } ?? image
                let state = Self.displayState(container.State)
                let running = container.State.lowercased() == "running"
                var general: [ResourceRow.Detail] = [
                    .init(label: "Name", value: name),
                    .init(label: "ID", value: String(container.Id.prefix(12)), clipboardValue: container.Id),
                    .init(label: "Image", value: image),
                    .init(label: "Status", value: container.Status),
                ]
                if let project = container.composeProject {
                    let service = container.Labels?["com.docker.compose.service"]
                    general.append(.init(label: "Compose", value: service.map { "\(project) · \($0)" } ?? project))
                }
                let network = running ? Self.networkDetails(container) : []
                var sections = [
                    ResourceRow.DetailSection(title: "", details: general),
                ]
                if running {
                    if !network.isEmpty {
                        sections.append(ResourceRow.DetailSection(title: "Network", details: network))
                    }
                    sections.append(ResourceRow.DetailSection(title: "Port Forwards", details: []))
                }
                return ResourceRow(
                    id: container.Id, name: name, secondary: image, tertiary: container.Status,
                    subtitle: subtitle, trailingStatus: state,
                    details: general + network, isRunning: running,
                    group: container.composeProject, ports: published, sections: sections
                )
            }
        case .images:
            [] // Images uses its own list model.
        case .networks:
            networks.map { network in
                let config = network.IPAM.Config ?? []
                let subnets = config.map(\.Subnet).filter { !$0.isEmpty }
                let gateways = config.map(\.Gateway).filter { !$0.isEmpty }
                let created = Self.createdDate(network.Created)
                return ResourceRow(
                    id: network.Id, name: network.Name, secondary: network.Driver,
                    tertiary: subnets.joined(separator: ", "), subtitle: Self.firstPlusCount(subnets) ?? "No subnet",
                    listSymbol: network.listSymbol,
                    details: [
                        .init(label: "Name", value: network.Name),
                        .init(label: "Network ID", value: String(network.Id.prefix(12)), clipboardValue: network.Id),
                        .init(label: "Created", value: created?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown"),
                        .init(label: "Driver", value: network.Driver == "host" ? "host (vmnet NAT)" : network.Driver),
                        .init(label: "Subnets", value: subnets.isEmpty ? "None" : subnets.joined(separator: "\n")),
                        .init(label: "Gateways", value: gateways.isEmpty ? "None" : gateways.joined(separator: "\n")),
                        .init(label: "IPv6", value: network.EnableIPv6 ? "Enabled" : "Disabled"),
                        .init(label: "Internal", value: network.Internal ? "Yes" : "No"),
                    ]
                )
            }
        case .volumes:
            volumeRows()
        case .builds, .pods, .services:
            []
        }
    }

    private func volumeRows() -> [ResourceRow] {
        var usersByVolume: [String: [String]] = [:]
        for container in containers {
            let names = Set((container.Mounts ?? []).compactMap { $0.Type == "volume" ? $0.Name : nil })
            for name in names {
                usersByVolume[name, default: []].append(container.displayName)
            }
        }
        return volumes.map { volume in
            let users = usersByVolume[volume.Name, default: []].sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let inUse = !users.isEmpty || (volume.UsageData?.RefCount ?? 0) > 0
            let size = (volume.UsageData?.Size).flatMap { $0 >= 0 ? $0 : nil }
            let sizeText = size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "Unknown"
            let created = Self.createdDate(volume.CreatedAt)
            return ResourceRow(
                id: volume.Name, name: volume.Name, secondary: volume.Driver, tertiary: volume.Mountpoint,
                subtitle: sizeText,
                details: [
                    .init(label: "Name", value: volume.Name),
                    .init(label: "Created", value: created?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown"),
                    .init(label: "Size", value: sizeText),
                    .init(label: "Used by", value: users.isEmpty ? (inUse ? "Unavailable" : "None") : users.joined(separator: "\n")),
                ],
                volumeInfo: .init(size: size, created: created, isInUse: inUse)
            )
        }
    }

    private static func createdDate(_ timestamp: String?) -> Date? {
        timestamp.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
    }

    /// Addresses the list API already reports. Empty when the container has no network endpoint.
    private static func networkDetails(_ container: Container) -> [ResourceRow.Detail] {
        let endpoints = (container.NetworkSettings?.Networks ?? [:])
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        var details: [ResourceRow.Detail] = []
        let ips = endpoints.compactMap { name, endpoint -> String? in
            guard let ip = endpoint.IPAddress, !ip.isEmpty else { return nil }
            return endpoints.count == 1 ? ip : "\(ip) (\(name))"
        }
        let ipv6 = endpoints.compactMap { name, endpoint -> String? in
            guard let ip = endpoint.GlobalIPv6Address, !ip.isEmpty else { return nil }
            return endpoints.count == 1 ? ip : "\(ip) (\(name))"
        }
        let gateways = endpoints.compactMap { _, endpoint -> String? in
            guard let gateway = endpoint.Gateway, !gateway.isEmpty else { return nil }
            return gateway
        }
        if !ips.isEmpty { details.append(.init(label: "IP", value: ips.joined(separator: "\n"))) }
        if !ipv6.isEmpty { details.append(.init(label: "IPv6", value: ipv6.joined(separator: "\n"))) }
        if let mode = container.HostConfig?.NetworkMode, !mode.isEmpty {
            details.append(.init(label: "Network", value: mode))
        } else if !endpoints.isEmpty {
            details.append(.init(label: "Network", value: endpoints.map(\.key).joined(separator: ", ")))
        }
        let uniqueGateways = gateways.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if !uniqueGateways.isEmpty {
            details.append(.init(label: "Gateway", value: uniqueGateways.joined(separator: "\n")))
        }
        return details
    }

    /// `docker create nginx` stores `nginx`; show the matching local tag when the reference has none.
    private static func imageDisplay(reference: String, imageID: String?, images: [Image]) -> String {
        let shortened = ImageReferenceDisplay.shortened(reference)
        if shortened.contains("@") || hasExplicitTag(shortened) { return shortened }
        let tags = (images.first { image in
            guard let imageID, !imageID.isEmpty else { return false }
            return image.Id == imageID || image.Id.hasSuffix(imageID) || imageID.hasSuffix(image.Id)
        }?.RepoTags ?? [])
            .filter { !$0.isEmpty && $0 != "<none>:<none>" && !$0.contains("@") }
            .map(ImageReferenceDisplay.shortened)
        let matches = tags.filter { $0 == shortened || $0.hasPrefix(shortened + ":") }
        if let latest = matches.first(where: { $0.hasSuffix(":latest") }) { return latest }
        return matches.first ?? tags.first ?? shortened
    }

    private static func hasExplicitTag(_ reference: String) -> Bool {
        let leaf = reference.split(separator: "/").last.map(String.init) ?? reference
        return leaf.contains(":")
    }

    private static func publishedPorts(_ ports: [Container.Port]?) -> [ResourceRow.PublishedPort] {
        (ports ?? []).compactMap { port in
            guard let published = port.PublicPort, published > 0 else { return nil }
            return ResourceRow.PublishedPort(
                hostIP: port.IP ?? "",
                hostPort: published,
                containerPort: port.PrivatePort,
                proto: port.Type
            )
        }
    }

    /// Short Docker State for list trailing (Running, Exited, …); unknown values keep the daemon text.
    private static func displayState(_ state: String) -> String {
        let trimmed = state.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return trimmed }
        return String(first).uppercased() + trimmed.dropFirst()
    }

    /// First published mapping plus "+N" when more exist; nil when nothing is published.
    private static func compactPortSummary(_ ports: [Container.Port]?) -> String? {
        let published = (ports ?? []).compactMap { port -> String? in
            guard let publicPort = port.PublicPort, publicPort > 0 else { return nil }
            let mapping = "\(publicPort)→\(port.PrivatePort)/\(port.Type)"
            guard let ip = port.IP, !ip.isEmpty, ip != "0.0.0.0", ip != "::" else { return mapping }
            let host = ip.contains(":") ? "[\(ip)]" : ip
            return "\(host):\(mapping)"
        }
        return firstPlusCount(published)
    }

    private static func firstPlusCount(_ values: [String]) -> String? {
        guard let first = values.first else { return nil }
        if values.count == 1 { return first }
        return "\(first) +\(values.count - 1)"
    }
}
