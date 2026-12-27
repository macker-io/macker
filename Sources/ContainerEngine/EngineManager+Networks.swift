import Containerization
import ContainerizationExtras
import Darwin
import Foundation

/// Docker-shaped networks on MicroVMs.
/// Bridge: one virtio-net to ``NetworkGateway`` (L3, DNS, NAT; host routes via utun + helper).
/// Host: per-network vmnet NAT. None: no NIC. macvlan/sidecar stay unimplemented.
extension EngineManager {
    static let builtinBridgeName = "bridge"
    static let builtinHostName = "host"
    static let builtinNoneName = "none"
    static let defaultBridgeSubnet = "172.17.0.0/16"
    static let defaultHostSubnet = "172.19.0.0/16"

    public func defaultBridgeSettings() throws -> DefaultBridgeSettings {
        let bridge = try resolveNetwork(Self.builtinBridgeName)
        return DefaultBridgeSettings(
            subnet: bridge.subnet, gateway: bridge.gateway, ipv6Enabled: bridge.enableIPv6,
            subnet6: bridge.subnet6, gateway6: bridge.gateway6,
            pendingSubnet: bridge.pendingIPv4Subnet, pendingError: pendingBridgeError
        )
    }

    /// A nil subnet cancels the pending change; it never changes the active network.
    public func saveDefaultBridgeSubnet(_ subnet: String?) throws -> DefaultBridgeSettings {
        var bridge = try resolveNetwork(Self.builtinBridgeName)
        if let subnet {
            guard containerNetworkTransitions == 0, startTasks.isEmpty else {
                throw EngineError.conflict("A container network transition is in progress. Try again when it finishes.")
            }
            try Self.requireUnusedBridge(bridge, containers: containers)
            guard subnet != bridge.subnet else {
                throw EngineError.invalidArgument("That is already the active IPv4 subnet. Use Cancel Pending Change to discard a pending subnet.")
            }
            _ = try Self.updatedBridge(bridge, subnet: subnet, networks: networks)
        } else if bridge.pendingIPv4Subnet == nil {
            return try defaultBridgeSettings()
        }
        bridge.pendingIPv4Subnet = subnet
        try persistNetwork(bridge)
        networks[bridge.id] = bridge
        pendingBridgeError = nil
        return try defaultBridgeSettings()
    }

    static func applyPendingBridge(
        into networks: inout [String: EngineNetwork], containers: [String: EngineContainer], root: URL
    ) -> String? {
        guard let bridge = networks.values.first(where: { $0.builtin && $0.name == builtinBridgeName }),
            let subnet = bridge.pendingIPv4Subnet
        else { return nil }
        do {
            try requireUnusedBridge(bridge, containers: containers)
            let updated = try updatedBridge(bridge, subnet: subnet, networks: networks)
            try writeNetwork(updated, to: root)
            networks[bridge.id] = updated
            return nil
        } catch {
            // Keep the active network if startup finds a conflict or cannot persist the promotion.
            return error.localizedDescription
        }
    }

    private static func requireUnusedBridge(_ bridge: EngineNetwork, containers: [String: EngineContainer]) throws {
        guard !containers.values.contains(where: { container in
            container.endpoints.contains { $0.networkID == bridge.id || $0.networkName == builtinBridgeName }
                || container.endpoints.isEmpty && ["", "default", builtinBridgeName, bridge.id].contains(container.networkMode)
        }) else {
            throw EngineError.conflict("The default bridge has attached containers (including stopped containers). Disconnect them before changing its IPv4 subnet.")
        }
    }

    private static func updatedBridge(
        _ bridge: EngineNetwork, subnet: String, networks: [String: EngineNetwork]
    ) throws -> EngineNetwork {
        guard let cidr = try? CIDRv4(subnet), "\(cidr.lower)/\(cidr.prefix.length)" == subnet else {
            throw EngineError.invalidArgument("Enter a canonical IPv4 network CIDR, such as 172.28.0.0/16 (no host bits).")
        }
        guard cidr.prefix.length <= 30 else {
            throw EngineError.invalidArgument("The subnet must have room for a gateway and at least one container address (/30 or larger).")
        }
        // Limit this host-routed bridge to private unicast address space.
        guard try ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"].contains(where: { raw in
            let block = try CIDRv4(raw)
            return block.contains(cidr.lower) && block.contains(cidr.upper)
        }) else {
            throw EngineError.invalidArgument("The default bridge must be entirely inside a private IPv4 range (RFC 1918).")
        }
        // Default Apple vmnet shared NAT and K3s pod/service ranges.
        for raw in ["192.168.64.0/24", "10.42.0.0/16", "10.43.0.0/16"] where try ipv4Overlap(cidr, raw) {
            throw EngineError.invalidArgument("Subnet \(subnet) overlaps reserved range \(raw).")
        }
        for network in networks.values where network.id != bridge.id && !network.subnet.isEmpty {
            if try ipv4Overlap(cidr, network.subnet) {
                throw EngineError.invalidArgument("Subnet \(subnet) overlaps network \(network.name) (\(network.subnet)).")
            }
        }
        try requireNoConnectedHostOverlap(cidr)
        // Never silently discard or migrate any existing IPAM reservations.
        guard bridge.ipRange.isEmpty, bridge.auxiliaryAddresses.isEmpty else {
            throw EngineError.conflict("The default bridge has custom IPv4 IPAM reservations and cannot be changed here.")
        }
        var updated = bridge
        updated.subnet = subnet
        updated.gateway = try resolvedGateway(nil, subnet: cidr)
        updated.pendingIPv4Subnet = nil
        var ipam = try NetworkIPAM(network: updated)
        _ = try ipam.allocate(id: "validation")
        return updated
    }

    private static func ipv4Overlap(_ candidate: CIDRv4, _ raw: String) throws -> Bool {
        let existing = try CIDRv4(raw)
        return existing.contains(candidate.lower) || candidate.contains(existing.lower)
    }

    /// Avoid taking over a directly connected Mac subnet (including live vmnet interfaces).
    /// This is rechecked at startup because the Mac may have joined another network.
    private static func requireNoConnectedHostOverlap(_ candidate: CIDRv4) throws {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else {
            throw EngineError.runtimeUnavailable("Could not check the Mac's IPv4 interfaces. Try again.")
        }
        defer { freeifaddrs(interfaces) }
        var next = interfaces
        while let current = next {
            let interface = current.pointee
            next = interface.ifa_next
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                let netmask = interface.ifa_netmask
            else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            // Darwin can omit trailing zero bytes from the mask sockaddr.
            let offset = MemoryLayout<sockaddr_in>.offset(of: \.sin_addr)!
            let rawMask = UnsafeRawBufferPointer(start: netmask, count: Int(netmask.pointee.sa_len))
            let mask = (offset..<(offset + 4)).reduce(UInt32(0)) { value, index in
                (value << 8) | (index < rawMask.count ? UInt32(rawMask[index]) : 0)
            }
            guard mask != 0 else { continue }
            if candidate.lower.value <= (ip | ~mask), (ip & mask) <= candidate.upper.value {
                let name = String(cString: interface.ifa_name)
                throw EngineError.invalidArgument("Subnet \(candidate) overlaps a directly connected Mac network on \(name).")
            }
        }
    }

    private func requireAttachable(_ network: EngineNetwork) throws {
        guard network.pendingIPv4Subnet == nil else {
            throw EngineError.conflict("The default bridge has a pending IPv4 change. Restart Macker or cancel the pending change before attaching containers.")
        }
    }

    public func listNetworks(filters: [String: [String]] = [:]) -> [EngineNetworkInspect] {
        var items = networks.values.map(inspectPayload)
        if let names = filters["name"], !names.isEmpty {
            items = items.filter { item in names.contains { item.network.name.contains($0) } }
        }
        if let ids = filters["id"], !ids.isEmpty {
            items = items.filter { item in ids.contains { item.network.id.hasPrefix($0) || item.network.id == $0 } }
        }
        if let drivers = filters["driver"], !drivers.isEmpty {
            items = items.filter { drivers.contains($0.network.driver) }
        }
        if let scopes = filters["scope"], !scopes.isEmpty {
            items = items.filter { scopes.contains($0.network.scope) }
        }
        if let labels = filters["label"], !labels.isEmpty {
            items = items.filter { FilterMatch.labels($0.network.labels, specs: labels) }
        }
        if let excluded = filters["label!"], !excluded.isEmpty {
            items = items.filter { !FilterMatch.labels($0.network.labels, specs: excluded) }
        }
        if let dangling = filters["dangling"], !dangling.isEmpty {
            let wantUnused = FilterMatch.isTrue(dangling)
            items = items.filter { wantUnused ? $0.containers.isEmpty : !$0.containers.isEmpty }
        }
        if let types = filters["type"], !types.isEmpty {
            items = items.filter { item in
                types.contains { type in
                    switch type {
                    case "builtin", "predefined": item.network.builtin
                    case "custom": !item.network.builtin
                    default: false
                    }
                }
            }
        }
        if let until = filters["until"]?.compactMap(ISO8601.parseTimestamp), let cutoff = until.min() {
            items = items.filter { $0.network.created < cutoff }
        }
        return items.sorted { $0.network.name < $1.network.name }
    }

    public func inspectNetwork(_ idOrName: String) throws -> EngineNetworkInspect {
        inspectPayload(try resolveNetwork(idOrName))
    }

    public func createNetwork(_ spec: EngineNetworkCreateSpec) async throws -> EngineNetworkInspect {
        await prepareGateway()
        let driver = spec.driver.isEmpty ? "bridge" : spec.driver
        guard driver == "bridge" else {
            throw EngineError.invalidArgument("network driver \"\(driver)\" is not supported")
        }
        guard spec.enableIPv4 else {
            throw EngineError.invalidArgument("IPv4 cannot be disabled")
        }
        let ipamDriver = spec.ipamDriver.isEmpty ? "default" : spec.ipamDriver
        guard ipamDriver == "default" else {
            throw EngineError.invalidArgument("ipam driver \"\(ipamDriver)\" is not supported")
        }

        let name = spec.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else {
            throw EngineError.invalidArgument("invalid name: name is empty")
        }
        guard Self.isValidNetworkName(name) else {
            throw EngineError.invalidArgument("invalid network name: \(name)")
        }
        if networks.values.contains(where: { $0.name == name }) {
            throw EngineError.conflict("network with name \(name) already exists")
        }

        let subnet = try spec.subnet.map { try Self.normalizedSubnet($0) } ?? nextSubnet()
        let cidr = try CIDRv4(subnet)
        guard !overlaps(cidr) else { throw EngineError.invalidArgument("subnet \(cidr) overlaps an existing network") }
        let gateway = try Self.resolvedGateway(spec.gateway, subnet: cidr)
        let enableIPv6 = spec.enableIPv6 || spec.subnet6 != nil || spec.gateway6 != nil
        let subnet6: String
        let gateway6: String
        if enableIPv6 {
            let resolved6 = try spec.subnet6.map { try Self.normalizedSubnet6($0) } ?? nextSubnet6()
            let cidr6 = try CIDRv6(resolved6)
            guard !overlaps(cidr6) else { throw EngineError.invalidArgument("subnet \(cidr6) overlaps an existing network") }
            subnet6 = resolved6
            gateway6 = try Self.resolvedGateway6(spec.gateway6, subnet: cidr6)
        } else {
            subnet6 = ""
            gateway6 = ""
        }
        let ipRange = try spec.ipRange.map { try Self.normalizedIPRange($0, subnet: cidr) } ?? ""
        let auxiliary = try Self.normalizedAuxiliaryAddresses(spec.auxiliaryAddresses, subnet: cidr)
        let network = EngineNetwork(
            id: Self.makeContainerID(),
            name: name,
            driver: driver,
            scope: "local",
            created: Date(),
            labels: spec.labels,
            subnet: subnet,
            gateway: gateway,
            subnet6: subnet6,
            gateway6: gateway6,
            internalNetwork: spec.internalNetwork,
            builtin: false,
            options: spec.options,
            ipRange: ipRange,
            auxiliaryAddresses: auxiliary,
            ipamDriver: ipamDriver,
            ipamOptions: spec.ipamOptions,
            enableIPv4: true,
            enableIPv6: enableIPv6
        )
        try persistNetwork(network)
        networks[network.id] = network
        await networkGateway.registerNetwork(network)
        await publish(
            EngineEvent(type: "network", action: "create", actorID: network.id, attributes: ["name": name, "type": driver])
        )
        return inspectPayload(network)
    }

    public func deleteNetwork(_ idOrName: String) async throws {
        let network = try resolveNetwork(idOrName)
        if network.builtin {
            throw EngineError.conflict("\(network.name) is a pre-defined network and cannot be removed")
        }
        if networkRefCount(network.id) > 0 {
            throw EngineError.conflict("network \(network.name) is in use")
        }
        try removeNetworkFiles(network.id)
        networks[network.id] = nil
        networkDataplane.remove(network.id)
        await networkGateway.unregisterNetwork(network.id)
        await publish(
            EngineEvent(type: "network", action: "destroy", actorID: network.id, attributes: ["name": network.name, "type": network.driver])
        )
    }

    public func pruneNetworks(filters: [String: [String]] = [:]) async throws -> (deleted: [String], spaceReclaimed: Int64) {
        let unused = listNetworks(filters: filters).filter { !$0.network.builtin && $0.containers.isEmpty }
        var deleted: [String] = []
        for item in unused {
            try await deleteNetwork(item.network.id)
            deleted.append(item.network.name)
        }
        return (deleted, 0)
    }

    public func connectNetwork(_ idOrName: String, spec: EngineNetworkConnectSpec) async throws {
        containerNetworkTransitions += 1
        defer { containerNetworkTransitions -= 1 }
        await prepareGateway()
        let network = try resolveNetwork(idOrName)
        try requireAttachable(network)
        var container = try resolveContainer(spec.container)
        try requireUnpaused(container, action: "connect")
        if container.endpoints.contains(where: { $0.networkID == network.id }) {
            throw EngineError.conflict("container \(container.name) is already connected to \(network.name)")
        }
        try validateAttachment(mode: container.networkMode, extra: network)
        if let ipv4 = spec.ipv4, !ipv4.isEmpty, network.driver != "bridge" {
            throw EngineError.invalidArgument("cannot assign a static IP on \(network.driver) networks")
        }
        if let ipv6 = spec.ipv6, !ipv6.isEmpty {
            guard network.driver == "bridge", network.enableIPv6 else {
                throw EngineError.invalidArgument("IPv6 is not enabled on network \(network.name)")
            }
            _ = try parseIPv6(ipv6)
        }

        let request = spec.asRequest(network: network.name)
        var attached = endpoint(for: network, request: request)
        if container.state == "running" {
            attached = try await attachRunningEndpoint(container, network: network, request: request)
        }
        if container.networkMode == "none", network.driver != "none" {
            container.endpoints = [attached]
            container.networkMode = network.name
        } else {
            container.endpoints.append(attached)
        }
        saveContainer(container)
        await publish(
            EngineEvent(
                type: "network",
                action: "connect",
                actorID: network.id,
                attributes: ["name": network.name, "container": container.id, "containerName": container.name]
            )
        )
    }

    public func disconnectNetwork(_ idOrName: String, container idOrContainer: String, force: Bool) async throws {
        containerNetworkTransitions += 1
        defer { containerNetworkTransitions -= 1 }
        let network = try resolveNetwork(idOrName)
        var container = try resolveContainer(idOrContainer)
        try requireUnpaused(container, action: "disconnect")
        guard container.endpoints.contains(where: { $0.networkID == network.id }) else {
            if force { return }
            throw EngineError.conflict("container \(container.name) is not connected to \(network.name)")
        }
        if container.state == "running" {
            try await detachRunningEndpoint(container, network: network)
        }
        container.endpoints.removeAll { $0.networkID == network.id }
        if container.endpoints.isEmpty {
            let none = try resolveNetwork(Self.builtinNoneName)
            container.endpoints = [endpoint(for: none, request: EngineEndpointRequest(network: none.name))]
            container.networkMode = "none"
        } else if let primary = container.endpoints.first {
            container.networkMode = primary.networkName
        }
        saveContainer(container)
        await publish(
            EngineEvent(
                type: "network",
                action: "disconnect",
                actorID: network.id,
                attributes: ["name": network.name, "container": container.id, "containerName": container.name]
            )
        )
    }

    func attachCreateEndpoints(_ spec: EngineContainerCreateSpec) throws -> (mode: String, endpoints: [EngineEndpoint], warnings: [String]) {
        var warnings: [String] = []
        let mode = normalizedNetworkMode(spec.networkMode)
        if mode.hasPrefix("container:") {
            throw EngineError.notImplemented(
                "network mode \(mode) is not supported: every container is a separate MicroVM with its own kernel, "
                    + "so it cannot join another container's network namespace; put both containers on one user-defined network instead"
            )
        }
        if mode == "macvlan" || mode == "ipvlan" {
            throw EngineError.notImplemented("network mode \(mode) is not implemented")
        }

        var requested = spec.endpointRequests
        if !requested.contains(where: { $0.network == mode || resolveNetworkName($0.network) == mode }) {
            requested.insert(EngineEndpointRequest(network: mode), at: 0)
        }

        var endpoints: [EngineEndpoint] = []
        for request in requested {
            let network = try resolveNetwork(request.network)
            try requireAttachable(network)
            try validateAttachment(mode: mode, extra: network)
            if !endpoints.contains(where: { $0.networkID == network.id }) {
                endpoints.append(endpoint(for: network, request: request))
            }
        }

        if mode == "host", !spec.portBindings.isEmpty {
            warnings.append("Published ports are discarded when using host network mode; ExposedPorts are mapped 1:1 on the Mac")
        }
        if mode == "none", !spec.portBindings.isEmpty {
            warnings.append("Published ports are discarded when using none network mode")
        }
        return (mode, endpoints, warnings)
    }

    func allocateInterfaces(for record: inout EngineContainer) async throws -> [any Interface] {
        await prepareGateway()
        var interfaces: [any Interface] = []
        var openedBridge = false
        for index in record.endpoints.indices {
            let network = try resolveNetwork(record.endpoints[index].networkID)
            _ = try NetworkAttachmentFactory.make(driver: network.driver)
            switch network.driver {
            case "none":
                continue
            case "host":
                let allocated = try allocateInterface(
                    network: network,
                    containerID: record.id,
                    secondary: !interfaces.isEmpty
                )
                record.endpoints[index].ipv4Address = allocated.ip
                record.endpoints[index].ipv4Prefix = allocated.prefix
                record.endpoints[index].gateway = allocated.gateway
                record.endpoints[index].macAddress = allocated.mac
                record.endpoints[index].networkName = network.name
                interfaces.append(allocated.interface)
            case "bridge":
                try await allocateBridgeEndpoint(
                    record: &record,
                    index: index,
                    network: network,
                    interfaces: &interfaces,
                    openedBridge: &openedBridge
                )
            default:
                throw EngineError.notImplemented("network driver \"\(network.driver)\" is not implemented")
            }
        }
        return interfaces
    }

    func releaseInterfaces(_ containerID: String, keepAddresses: Bool = true) async {
        let nics = guestNics.removeValue(forKey: containerID) ?? []
        let networkIDs: Set<String>
        if !nics.isEmpty {
            networkIDs = Set(nics.map(\.networkID))
        } else if let record = containers[containerID] {
            networkIDs = record.networkIDs
        } else {
            networkIDs = Set(networkDataplane.ids)
        }
        for networkID in networkIDs {
            releaseVmnet(networkID: networkID, containerID: containerID)
        }
        if keepAddresses {
            await networkGateway.detach(containerID: containerID)
        } else {
            await networkGateway.forget(containerID: containerID)
        }
    }

    func recordGuestNics(_ record: EngineContainer) {
        var nics: [GuestNic] = []
        var sawBridge = false
        for endpoint in record.endpoints where !endpoint.ipv4Address.isEmpty {
            let driver = networks[endpoint.networkID]?.driver ?? ""
            if driver == "bridge" {
                if !sawBridge {
                    nics.append(
                        GuestNic(
                            interfaceName: "eth0",
                            networkID: endpoint.networkID,
                            ipv4Address: endpoint.ipv4Address,
                            ipv4Prefix: endpoint.ipv4Prefix,
                            gateway: endpoint.gateway,
                            macAddress: endpoint.macAddress,
                            inUse: true
                        )
                    )
                    sawBridge = true
                }
                continue
            }
            if driver == "host" {
                nics.append(
                    GuestNic(
                        interfaceName: "eth\(nics.count)",
                        networkID: endpoint.networkID,
                        ipv4Address: endpoint.ipv4Address,
                        ipv4Prefix: endpoint.ipv4Prefix,
                        gateway: endpoint.gateway,
                        macAddress: endpoint.macAddress,
                        inUse: true
                    )
                )
            }
        }
        guestNics[record.id] = nics
    }

    private func addGuestBridgeAddress(_ containerID: String, ip: String, gateway: String) async throws {
        let cidr = try CIDRv4("\(ip)/32")
        let gatewayIP = try parseIPv4(gateway)
        let sourceIP = try parseIPv4(ip)
        do {
            try await withGuestAgent(containerID) { agent in
                try await agent.addressAdd(name: "eth0", address: InterfaceAddress(ipv4Address: cidr))
                try await agent.routeAddLink(
                    name: "eth0",
                    route: LinkRoute(ipv4Destination: gatewayIP, ipv4Source: sourceIP)
                )
            }
        } catch {
            if await guestHasAddress(containerID, ip: ip) {
                _ = try? await runGuest(
                    containerID,
                    command: ["ip", "route", "add", "\(gateway)/32", "dev", "eth0"],
                    privileged: true
                )
                return
            }
            let added = try? await runGuest(
                containerID,
                command: ["ip", "addr", "add", "\(ip)/32", "dev", "eth0"],
                privileged: true
            )
            if added?.code != 0, !(await guestHasAddress(containerID, ip: ip)) {
                throw error
            }
            _ = try? await runGuest(
                containerID,
                command: ["ip", "route", "add", "\(gateway)/32", "dev", "eth0"],
                privileged: true
            )
        }
    }

    private func removeGuestBridgeAddress(_ containerID: String, ip: String) async throws {
        guard await guestHasAddress(containerID, ip: ip) else { return }
        var deleted = try? await runGuest(
            containerID,
            command: ["ip", "addr", "del", "\(ip)/32", "dev", "eth0"],
            privileged: true
        )
        if deleted?.code != 0 {
            deleted = try? await runGuest(
                containerID,
                command: ["ip", "addr", "del", ip, "dev", "eth0"],
                privileged: true
            )
        }
        if await guestHasAddress(containerID, ip: ip) {
            throw EngineError.runtimeUnavailable(
                "failed to remove \(ip) from eth0 (exit \(deleted?.code ?? -1))"
            )
        }
    }

    private func guestHasAddress(_ containerID: String, ip: String) async -> Bool {
        let show = try? await runGuest(containerID, command: ["ip", "-o", "addr", "show", "dev", "eth0"])
        guard let text = show?.stdout else { return false }
        return text.contains(" \(ip)/") || text.contains(" \(ip) ")
    }

    func applySecondaryBridgeAddresses(_ record: EngineContainer) async throws {
        let bridges = record.endpoints.filter { endpoint in
            networks[endpoint.networkID]?.driver == "bridge" && !endpoint.ipv4Address.isEmpty
        }
        for endpoint in bridges.dropFirst() {
            try await addGuestBridgeAddress(record.id, ip: endpoint.ipv4Address, gateway: endpoint.gateway)
        }
    }

    func prepareGateway() async {
        guard !gatewayReady else { return }
        gatewayReady = true
        for network in networks.values {
            await networkGateway.registerNetwork(network)
        }
        for container in containers.values {
            for endpoint in container.endpoints {
                guard networks[endpoint.networkID]?.driver == "bridge",
                    !endpoint.ipv4Address.isEmpty,
                    let ip = try? IPv4Address(endpoint.ipv4Address)
                else { continue }
                try? await networkGateway.reserve(
                    endpoint.networkID,
                    key: NetworkGateway.endpointKey(containerID: container.id, networkID: endpoint.networkID),
                    ip: ip
                )
            }
        }
    }

    private func allocateBridgeEndpoint(
        record: inout EngineContainer,
        index: Int,
        network: EngineNetwork,
        interfaces: inout [any Interface],
        openedBridge: inout Bool
    ) async throws {
        await networkGateway.registerNetwork(network)
        let key = NetworkGateway.endpointKey(containerID: record.id, networkID: network.id)
        let ip: IPv4Address
        if !record.endpoints[index].ipv4Address.isEmpty,
            let existing = try? IPv4Address(record.endpoints[index].ipv4Address)
        {
            try await networkGateway.reserve(network.id, key: key, ip: existing)
            ip = existing
        } else {
            ip = try await allocateBridgeIP(networkID: network.id, key: key, requested: nil)
        }
        record.endpoints[index].ipv4Address = ip.description
        record.endpoints[index].ipv4Prefix = 32
        record.endpoints[index].gateway = network.gateway
        record.endpoints[index].networkName = network.name

        var ip6: IPv6Address?
        var prefix6 = 0
        var gateway6: IPv6Address?
        if network.enableIPv6, !network.subnet6.isEmpty, !network.gateway6.isEmpty {
            if !record.endpoints[index].ipv6Address.isEmpty,
                let existing6 = try? IPv6Address(record.endpoints[index].ipv6Address)
            {
                try await networkGateway.reserve6(network.id, key: key, ip: existing6)
                ip6 = existing6
            } else {
                ip6 = try await allocateBridgeIPv6(networkID: network.id, key: key, requested: nil)
            }
            prefix6 = prefixLength6(network.subnet6)
            gateway6 = try? IPv6Address(network.gateway6)
            record.endpoints[index].ipv6Address = ip6?.description ?? ""
            record.endpoints[index].ipv6Prefix = prefix6
            record.endpoints[index].ipv6Gateway = network.gateway6
        }

        await networkGateway.bind(
            containerID: record.id,
            containerName: record.name,
            hostname: record.hostname,
            network: network,
            ip: ip,
            ip6: ip6,
            aliases: record.endpoints[index].aliases
        )
        if !openedBridge {
            let cidr = try CIDRv4("\(ip.description)/32")
            let gatewayIP = try parseIPv4(network.gateway)
            let cidr6 = ip6.flatMap { try? CIDRv6("\($0.description)/\(prefix6)") }
            let iface = try await networkGateway.openLink(
                containerID: record.id,
                primary: cidr,
                gateway: gatewayIP,
                ipv6: cidr6,
                ipv6Gateway: gateway6
            )
            record.endpoints[index].macAddress = iface.macAddress?.description ?? ""
            interfaces.append(iface)
            openedBridge = true
        } else if let mac = interfaces.first?.macAddress?.description {
            record.endpoints[index].macAddress = mac
        }
    }

    private func attachRunningEndpoint(
        _ container: EngineContainer,
        network: EngineNetwork,
        request: EngineEndpointRequest
    ) async throws -> EngineEndpoint {
        _ = try NetworkAttachmentFactory.make(driver: network.driver)
        if network.driver == "host" {
            guard let nic = guestNic(container.id, networkID: network.id, inUse: false) else {
                throw EngineError.notImplemented(
                    "cannot hot-plug a new network interface on a running MicroVM; stop the container, connect, then start"
                )
            }
            try await withGuestAgent(container.id) { agent in
                try await agent.up(name: nic.interfaceName, mtu: nil)
            }
            setGuestNicInUse(container.id, networkID: network.id, inUse: true)
            return nic.asEndpoint(
                network: network,
                aliases: request.aliases,
                driverOpts: request.driverOpts,
                gwPriority: request.gwPriority,
                linkLocalIPs: request.linkLocalIPs
            )
        }
        guard network.driver == "bridge" else {
            throw EngineError.notImplemented("connecting a running container to \(network.name) is not implemented")
        }
        let hasBridgeNIC = container.endpoints.contains { endpoint in
            networks[endpoint.networkID]?.driver == "bridge" && !endpoint.ipv4Address.isEmpty
        }
        guard hasBridgeNIC else {
            throw EngineError.notImplemented(
                "cannot hot-plug a new network interface on a running MicroVM; stop the container, connect, then start"
            )
        }
        await prepareGateway()
        await networkGateway.registerNetwork(network)
        let key = NetworkGateway.endpointKey(containerID: container.id, networkID: network.id)
        let ip = try await allocateBridgeIP(networkID: network.id, key: key, requested: request.ipv4)
        try await addGuestBridgeAddress(container.id, ip: ip.description, gateway: network.gateway)
        var ip6: IPv6Address?
        var prefix6 = 0
        if network.enableIPv6, !network.subnet6.isEmpty {
            ip6 = try await allocateBridgeIPv6(networkID: network.id, key: key, requested: request.ipv6)
            prefix6 = prefixLength6(network.subnet6)
            if let ip6 {
                try await addGuestBridgeIPv6Address(container.id, ip6: ip6.description, prefix: prefix6)
            }
        }
        await networkGateway.bind(
            containerID: container.id,
            containerName: container.name,
            hostname: container.hostname,
            network: network,
            ip: ip,
            ip6: ip6,
            aliases: request.aliases
        )
        let mac = container.endpoints.first(where: { !$0.macAddress.isEmpty })?.macAddress ?? ""
        return EngineEndpoint(
            networkID: network.id,
            networkName: network.name,
            ipv4Address: ip.description,
            ipv4Prefix: 32,
            gateway: network.gateway,
            ipv6Address: ip6?.description ?? "",
            ipv6Prefix: prefix6,
            ipv6Gateway: network.gateway6,
            macAddress: mac,
            aliases: request.aliases,
            driverOpts: request.driverOpts,
            gwPriority: request.gwPriority,
            linkLocalIPs: request.linkLocalIPs
        )
    }

    private func detachRunningEndpoint(_ container: EngineContainer, network: EngineNetwork) async throws {
        if network.driver == "host" {
            guard let nic = guestNic(container.id, networkID: network.id, inUse: true) else {
                return
            }
            try await withGuestAgent(container.id) { agent in
                try await agent.down(name: nic.interfaceName)
            }
            setGuestNicInUse(container.id, networkID: network.id, inUse: false)
            return
        }
        guard network.driver == "bridge" else { return }
        guard let endpoint = container.endpoints.first(where: { $0.networkID == network.id }),
            !endpoint.ipv4Address.isEmpty
        else { return }
        let remaining = container.endpoints.filter { item in
            item.networkID != network.id && networks[item.networkID]?.driver == "bridge"
        }
        if remaining.isEmpty {
            try await withGuestAgent(container.id) { agent in
                try await agent.down(name: "eth0")
            }
        } else {
            try await removeGuestBridgeAddress(container.id, ip: endpoint.ipv4Address)
        }
        await networkGateway.unbind(containerID: container.id, networkID: network.id)
    }

    private func guestNic(_ containerID: String, networkID: String, inUse: Bool) -> GuestNic? {
        guestNics[containerID]?.first { $0.networkID == networkID && $0.inUse == inUse }
    }

    private func setGuestNicInUse(_ containerID: String, networkID: String, inUse: Bool) {
        guard var nics = guestNics[containerID],
            let index = nics.firstIndex(where: { $0.networkID == networkID })
        else { return }
        nics[index].inUse = inUse
        guestNics[containerID] = nics
    }

    func dnsConfig(for record: EngineContainer) -> DNS? {
        let attached = record.endpoints.compactMap { endpoint in networks[endpoint.networkID] }
        guard attached.contains(where: { $0.driver != "none" }) else {
            return nil
        }
        var nameservers: [String]
        if let bridgeGateway = record.endpoints.first(where: {
            networks[$0.networkID]?.driver == "bridge" && !$0.gateway.isEmpty
        })?.gateway {
            nameservers = [bridgeGateway]
        } else if !record.run.dns.isEmpty {
            nameservers = record.run.dns
        } else {
            nameservers = DNS.defaultNameservers + ["8.8.8.8"]
        }
        var dns = DNS(nameservers: nameservers)
        if !record.run.dnsSearch.isEmpty {
            dns.searchDomains = record.run.dnsSearch
        }
        if !record.run.dnsOptions.isEmpty {
            dns.options = record.run.dnsOptions
        }
        return dns
    }

    func startPortPublishers(_ record: EngineContainer) async throws {
        let mode = normalizedNetworkMode(record.networkMode)
        guard mode != "none" else { return }
        let ip = record.endpoints.first(where: { !$0.ipv4Address.isEmpty })?.ipv4Address ?? ""
        guard !ip.isEmpty else { return }

        let bindings = mode == "host" ? record.exposedPorts : record.portBindings
        try checkPortAllocation(bindings, for: record.id)

        let bridgeTarget = record.endpoints.first { endpoint in
            networks[endpoint.networkID]?.driver == "bridge" && !endpoint.ipv4Address.isEmpty
        }
        var updated = record
        var published: [EnginePortBinding] = []
        for (index, binding) in bindings.enumerated() {
            let key = "\(record.id):\(index)"
            let destIP: String
            let destPort: Int
            if let bridgeTarget,
                binding.hostIP.contains(":"),
                !bridgeTarget.ipv6Address.isEmpty,
                await networkGateway.utunReady
            {
                destIP = bridgeTarget.ipv6Address
                destPort = binding.containerPort
            } else if let bridgeTarget, let guestIP = try? IPv4Address(bridgeTarget.ipv4Address) {
                let target = try await networkGateway.portPublishTarget(
                    guestIP: guestIP,
                    guestPort: UInt16(binding.containerPort),
                    udp: binding.protocolName.lowercased() == "udp"
                )
                destIP = target.ip
                destPort = target.port
            } else {
                destIP = ip
                destPort = binding.containerPort
            }
            let bound = try await portPublisher.publish(
                key: key,
                hostIP: binding.hostIP,
                hostPort: binding.hostPort,
                containerIP: destIP,
                containerPort: destPort,
                protocolName: binding.protocolName,
                localIP: destIP == "127.0.0.1" ? "" : (bridgeTarget?.gateway ?? "")
            )
            published.append(
                EnginePortBinding(
                    hostIP: binding.hostIP,
                    hostPort: bound,
                    containerPort: binding.containerPort,
                    protocolName: binding.protocolName
                )
            )
        }
        updated.portBindings = published
        saveContainer(updated)
    }

    /// The OS cannot catch every clash (listeners use address reuse so a restarted container can
    /// rebind at once), so the daemon keeps Docker's port-allocator rule itself: one host
    /// address:port per protocol across all running containers.
    func checkPortAllocation(_ bindings: [EnginePortBinding], for containerID: String) throws {
        let mine = bindings.filter { $0.hostPort != 0 }
        for (index, binding) in mine.enumerated() where mine[..<index].contains(where: binding.conflicts) {
            throw EngineError.conflict(binding.allocatedError)
        }
        for other in containers.values where other.id != containerID && vms[other.id] != nil {
            let mode = normalizedNetworkMode(other.networkMode)
            let held = mode == "host" ? other.exposedPorts : other.portBindings
            for binding in mine where held.contains(where: binding.conflicts) {
                throw EngineError.conflict(binding.allocatedError)
            }
        }
    }

    func stopPortPublishers(_ containerID: String) async {
        portPublisher.unpublish(keysMatching: "\(containerID):")
        guard let record = containers[containerID] else { return }
        let guest = record.endpoints.first { endpoint in
            networks[endpoint.networkID]?.driver == "bridge" && !endpoint.ipv4Address.isEmpty
        }
        guard let guest, let guestIP = try? IPv4Address(guest.ipv4Address) else { return }
        for binding in record.portBindings {
            await networkGateway.stopPortRelay(
                guestIP: guestIP,
                guestPort: UInt16(binding.containerPort),
                udp: binding.protocolName.lowercased() == "udp"
            )
        }
    }

    func resolveNetwork(_ idOrName: String) throws -> EngineNetwork {
        let key = idOrName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let network = networks[key] {
            return network
        }
        if let network = networks.values.first(where: { $0.name == key || $0.id.hasPrefix(key) }) {
            return network
        }
        throw EngineError.networkNotFound("network \(idOrName) not found")
    }

    static func loadNetworks(from root: URL) -> [String: EngineNetwork] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let dirs = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var loaded: [String: EngineNetwork] = [:]
        for dir in dirs {
            let config = dir.appendingPathComponent("config.json")
            guard let data = try? Data(contentsOf: config),
                let network = try? decoder.decode(EngineNetwork.self, from: data)
            else {
                continue
            }
            loaded[network.id] = network
        }
        return loaded
    }

    static func ensureBuiltinNetworks(into networks: inout [String: EngineNetwork], root: URL) throws {
        try ensureBuiltin(
            name: builtinBridgeName,
            driver: "bridge",
            subnet: defaultBridgeSubnet,
            into: &networks,
            root: root
        )
        try ensureBuiltin(
            name: builtinHostName,
            driver: "host",
            subnet: defaultHostSubnet,
            into: &networks,
            root: root
        )
        try ensureBuiltin(
            name: builtinNoneName,
            driver: "none",
            subnet: "",
            into: &networks,
            root: root
        )
    }

    static func isValidNetworkName(_ name: String) -> Bool {
        guard let first = name.first, first.isLetter || first.isNumber else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" }
    }

    private func inspectPayload(_ network: EngineNetwork) -> EngineNetworkInspect {
        let attached: [EngineNetworkContainer] = containers.values.compactMap { container in
            guard !container.isSystem, let endpoint = container.endpoints.first(where: { $0.networkID == network.id }) else {
                return nil
            }
            let prefix = endpoint.ipv4Prefix > 0 ? endpoint.ipv4Prefix : prefixLength(network.subnet)
            let cidr = endpoint.ipv4Address.isEmpty ? "" : "\(endpoint.ipv4Address)/\(prefix)"
            let prefix6 = endpoint.ipv6Prefix > 0 ? endpoint.ipv6Prefix : prefixLength6(network.subnet6)
            let cidr6 = endpoint.ipv6Address.isEmpty ? "" : "\(endpoint.ipv6Address)/\(prefix6)"
            return EngineNetworkContainer(
                id: container.id,
                name: container.name,
                endpointID: String(container.id.prefix(12)) + String(network.id.prefix(12)),
                macAddress: endpoint.macAddress,
                ipv4Address: cidr,
                ipv6Address: cidr6
            )
        }
        return EngineNetworkInspect(network: network, containers: attached.sorted { $0.name < $1.name })
    }

    private func endpoint(for network: EngineNetwork, request: EngineEndpointRequest) -> EngineEndpoint {
        EngineEndpoint(
            networkID: network.id,
            networkName: network.name,
            ipv4Address: request.ipv4 ?? "",
            ipv4Prefix: prefixLength(network.subnet),
            gateway: network.gateway,
            ipv6Address: request.ipv6 ?? "",
            ipv6Prefix: network.enableIPv6 ? prefixLength6(network.subnet6) : 0,
            ipv6Gateway: network.gateway6,
            macAddress: request.macAddress ?? "",
            aliases: request.aliases,
            driverOpts: request.driverOpts,
            gwPriority: request.gwPriority,
            linkLocalIPs: request.linkLocalIPs
        )
    }

    private func allocateBridgeIP(networkID: String, key: String, requested: String?) async throws -> IPv4Address {
        if let requested, !requested.isEmpty {
            let ip = try parseIPv4(requested)
            try await networkGateway.reserve(networkID, key: key, ip: ip)
            return ip
        }
        return try await networkGateway.allocate(networkID, key: key)
    }

    private func allocateBridgeIPv6(networkID: String, key: String, requested: String?) async throws -> IPv6Address {
        if let requested, !requested.isEmpty {
            let ip = try parseIPv6(requested)
            try await networkGateway.reserve6(networkID, key: key, ip: ip)
            return ip
        }
        return try await networkGateway.allocate6(networkID, key: key)
    }

    private func addGuestBridgeIPv6Address(_ containerID: String, ip6: String, prefix: Int) async throws {
        _ = try? await runGuest(
            containerID,
            command: ["ip", "-6", "addr", "add", "\(ip6)/\(prefix)", "dev", "eth0"],
            privileged: true
        )
    }

    private func parseIPv6(_ raw: String) throws -> IPv6Address {
        do {
            return try IPv6Address(raw)
        } catch {
            throw EngineError.invalidArgument("invalid IPv6 address \(raw)")
        }
    }

    private func prefixLength6(_ subnet: String) -> Int {
        guard let split = subnet.split(separator: "/").last, let prefix = Int(split), prefix > 0 else { return 64 }
        return prefix
    }

    private func nextSubnet6() throws -> String {
        for index in 1...65_535 {
            let hex = String(index, radix: 16)
            let candidate = "fd00:10:0:\(hex)::/64"
            if try overlaps(CIDRv6(candidate)) {
                continue
            }
            return candidate
        }
        throw EngineError.conflict("no IPv6 ULA subnets left")
    }

    private static func normalizedSubnet6(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let cidr = try CIDRv6(trimmed)
        return "\(cidr.lower.description)/\(cidr.prefix.length)"
    }

    private static func resolvedGateway6(_ raw: String?, subnet: CIDRv6) throws -> String {
        if let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let ip = try IPv6Address(raw)
            guard subnet.contains(ip), ip != subnet.lower else {
                throw EngineError.invalidArgument("gateway \(raw) is outside subnet \(subnet)")
            }
            return ip.description
        }
        guard subnet.lower != subnet.upper else { throw EngineError.invalidArgument("no usable IPv6 gateway in subnet") }
        return IPv6Address(subnet.lower.value &+ 1).description
    }

    private func parseIPv4(_ raw: String) throws -> IPv4Address {
        do {
            return try IPv4Address(raw)
        } catch {
            throw EngineError.invalidArgument("invalid IPv4 address \(raw)")
        }
    }

    private func validateAttachment(mode: String, extra: EngineNetwork) throws {
        if mode == "host", extra.name != Self.builtinHostName, extra.driver != "host" {
            throw EngineError.invalidArgument("cannot connect host-mode containers to \(extra.name)")
        }
        if mode == "none", extra.name != Self.builtinNoneName, extra.driver != "none" {
            throw EngineError.invalidArgument("cannot connect none-mode containers to \(extra.name)")
        }
    }

    private func normalizedNetworkMode(_ raw: String) -> String {
        let mode = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode.isEmpty || mode == "default" || mode == "bridge" {
            return Self.builtinBridgeName
        }
        return mode
    }

    private func resolveNetworkName(_ idOrName: String) -> String? {
        (try? resolveNetwork(idOrName))?.name
    }

    private func networkRefCount(_ id: String) -> Int {
        containers.values.filter { container in
            container.endpoints.contains { $0.networkID == id }
        }.count
    }

    private func overlaps(_ candidate: CIDRv4) -> Bool {
        networks.values.contains { network in
            (try? Self.ipv4Overlap(candidate, network.subnet)) == true
                || network.pendingIPv4Subnet.map { (try? Self.ipv4Overlap(candidate, $0)) == true } == true
        }
    }

    private func overlaps(_ candidate: CIDRv6) -> Bool {
        networks.values.contains { network in
            guard let existing = try? CIDRv6(network.subnet6) else { return false }
            return existing.contains(candidate.lower) || candidate.contains(existing.lower)
        }
    }

    private func nextSubnet() throws -> String {
        for octet in 17...31 {
            let candidate = "172.\(octet).0.0/16"
            if try overlaps(CIDRv4(candidate)) {
                continue
            }
            return candidate
        }
        throw EngineError.invalidArgument("no free 172.x.0.0/16 subnet")
    }

    private func persistNetwork(_ network: EngineNetwork) throws {
        try Self.writeNetwork(network, to: networkRoot)
    }

    private static func writeNetwork(_ network: EngineNetwork, to root: URL) throws {
        let dir = root.appendingPathComponent(network.id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(network).write(to: dir.appendingPathComponent("config.json"), options: .atomic)
    }

    private func removeNetworkFiles(_ id: String) throws {
        let dir = networkRoot.appendingPathComponent(id, isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    private func prefixLength(_ subnet: String) -> Int {
        let parts = subnet.split(separator: "/")
        return parts.count == 2 ? Int(parts[1]) ?? 16 : 16
    }

    private static func normalizedSubnet(_ raw: String) throws -> String {
        do {
            return try CIDRv4(raw).description
        } catch {
            throw EngineError.invalidArgument("invalid subnet \(raw)")
        }
    }

    private static func normalizedIPRange(_ raw: String, subnet: CIDRv4) throws -> String {
        let range: CIDRv4
        do {
            range = try CIDRv4(raw)
        } catch {
            throw EngineError.invalidArgument("invalid ip-range \(raw)")
        }
        guard range.lower.value >= subnet.lower.value, range.upper.value <= subnet.upper.value else {
            throw EngineError.invalidArgument("ip-range \(raw) is not contained in subnet \(subnet)")
        }
        return range.description
    }

    private static func resolvedGateway(_ raw: String?, subnet: CIDRv4) throws -> String {
        guard subnet.prefix.length <= 30 else { throw EngineError.invalidArgument("no usable gateway in subnet \(subnet)") }
        guard let raw, !raw.isEmpty else { return subnet.gateway.description }
        let ip = try parseAddress(raw, what: "gateway")
        guard subnet.contains(ip), ip != subnet.lower, ip != subnet.upper else {
            throw EngineError.invalidArgument("gateway \(raw) is not in subnet \(subnet)")
        }
        return ip.description
    }

    private static func normalizedAuxiliaryAddresses(
        _ addresses: [String: String],
        subnet: CIDRv4
    ) throws -> [String: String] {
        var result: [String: String] = [:]
        for (name, raw) in addresses {
            let ip = try parseAddress(raw, what: "aux-address")
            guard subnet.contains(ip) else {
                throw EngineError.invalidArgument("aux-address \(raw) is not in subnet \(subnet)")
            }
            result[name] = ip.description
        }
        return result
    }

    private static func parseAddress(_ raw: String, what: String) throws -> IPv4Address {
        do {
            return try IPv4Address(raw)
        } catch {
            throw EngineError.invalidArgument("invalid \(what) \(raw)")
        }
    }

    private static func ensureBuiltin(
        name: String,
        driver: String,
        subnet: String,
        into networks: inout [String: EngineNetwork],
        root: URL
    ) throws {
        if networks.values.contains(where: { $0.name == name }) {
            return
        }
        let network = EngineNetwork(
            id: makeContainerID(),
            name: name,
            driver: driver,
            scope: "local",
            created: Date(),
            labels: [:],
            subnet: subnet,
            gateway: subnet.isEmpty ? "" : try resolvedGateway(nil, subnet: CIDRv4(subnet)),
            internalNetwork: false,
            builtin: true
        )
        try writeNetwork(network, to: root)
        networks[network.id] = network
    }

    private struct AllocatedInterface {
        var interface: any Interface
        var ip: String
        var prefix: Int
        var gateway: String
        var mac: String
    }

    private func allocateInterface(network: EngineNetwork, containerID: String, secondary: Bool) throws -> AllocatedInterface {
        guard #available(macOS 26.0, *) else {
            throw EngineError.runtimeUnavailable("container networking requires macOS 26 or later")
        }
        var vmnet = try vmnetNetwork(for: network)
        releaseVmnetLocked(vmnet: &vmnet, containerID: containerID)
        let created: (any Interface)?
        if network.internalNetwork || secondary {
            created = try vmnet.createInterfaceWithoutGateway(containerID)
        } else {
            created = try vmnet.createInterface(containerID)
        }
        networkDataplane.set(network.id, vmnet)
        guard let created else {
            throw EngineError.runtimeUnavailable("failed to allocate an interface on network \(network.name)")
        }

        let actualSubnet = vmnet.subnet.description
        let actualGateway = vmnet.ipv4Gateway.description
        if var stored = networks[network.id], stored.subnet != actualSubnet || stored.gateway != actualGateway {
            stored.subnet = actualSubnet
            stored.gateway = actualGateway
            networks[network.id] = stored
            try? persistNetwork(stored)
        }

        return AllocatedInterface(
            interface: created,
            ip: created.ipv4Address.address.description,
            prefix: Int(created.ipv4Address.prefix.length),
            gateway: created.ipv4Gateway?.description ?? actualGateway,
            mac: created.macAddress?.description ?? ""
        )
    }

    @available(macOS 26.0, *)
    private func vmnetNetwork(for network: EngineNetwork) throws -> VmnetNetwork {
        if let existing = networkDataplane.get(network.id) {
            return existing
        }
        if !network.subnet.isEmpty, let cidr = try? CIDRv4(network.subnet) {
            do {
                let created = try VmnetNetwork(subnet: cidr)
                networkDataplane.set(network.id, created)
                return created
            } catch {
                let created = try VmnetNetwork()
                networkDataplane.set(network.id, created)
                return created
            }
        }
        let created = try VmnetNetwork()
        networkDataplane.set(network.id, created)
        return created
    }

    private func releaseVmnet(networkID: String, containerID: String) {
        guard #available(macOS 26.0, *) else { return }
        guard var vmnet = networkDataplane.get(networkID) else { return }
        releaseVmnetLocked(vmnet: &vmnet, containerID: containerID)
        networkDataplane.set(networkID, vmnet)
    }

    @available(macOS 26.0, *)
    private func releaseVmnetLocked(vmnet: inout VmnetNetwork, containerID: String) {
        try? vmnet.releaseInterface(containerID)
    }
}
