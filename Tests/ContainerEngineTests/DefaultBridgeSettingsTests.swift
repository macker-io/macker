import Foundation
import Testing
@testable import ContainerEngine
@testable import DockerAPIAdapter

struct DefaultBridgeSettingsTests {
    private static let path = "/macker/network/default-bridge"
    private static let proposed = "172.28.141.0/30"

    private func save(_ subnet: String, on router: Router) async throws -> HTTPResponse {
        await router.handle(try RouterTestSupport.request("PUT", Self.path, body: ["subnet": subnet]))
    }

    @Test func pendingChangePromotesOnRestartWithoutReplacingOtherNetworks() async throws {
        try await TemporaryDirectory.with("macker-bridge-settings") { store in
            let original: EngineNetwork
            let custom: EngineNetwork
            do {
                let engine = try EngineManager(storePath: store)
                let router = Router(engine: engine)
                original = try await engine.inspectNetwork("bridge").network
                custom = try await engine.createNetwork(.init(name: "other", subnet: "172.24.0.0/16")).network
                let saved = try await save(Self.proposed, on: router)
                #expect(saved.status == 200)
                let body = try RouterTestSupport.jsonObject(saved)
                #expect(body["subnet"] as? String == original.subnet)
                #expect(body["gateway"] as? String == original.gateway)
                #expect(body["pendingSubnet"] as? String == Self.proposed)
                #expect(try await engine.inspectNetwork("bridge").network.subnet == original.subnet)

                let rejected = await router.handle(try RouterTestSupport.request(
                    "POST", "/networks/create", body: ["Name": "overlap", "IPAM": ["Config": [["Subnet": Self.proposed]]]]
                ))
                #expect(rejected.status == 400)

                try await RouterTestSupport.importTagged(engine, repo: "alpine")
                let rejectedCreate = await router.handle(try RouterTestSupport.request(
                    "POST", "/containers/create", body: ["Image": "alpine:latest"]
                ))
                #expect(rejectedCreate.status == 409)
                let otherCreate = await router.handle(try RouterTestSupport.request(
                    "POST", "/containers/create", body: ["Image": "alpine:latest", "HostConfig": ["NetworkMode": "other"]]
                ))
                #expect(otherCreate.status == 201)
                let otherID = try #require(try RouterTestSupport.jsonObject(otherCreate)["Id"] as? String)
                let rejectedConnect = await router.handle(try RouterTestSupport.request(
                    "POST", "/networks/bridge/connect", body: ["Container": otherID]
                ))
                #expect(rejectedConnect.status == 409)
                let activeIP = try await engine.networkGateway.allocate(original.id, key: "test")
                #expect(activeIP.description == "172.17.0.2")
                await engine.shutdown()
            }

            let restarted = try EngineManager(storePath: store)
            let router = Router(engine: restarted)
            let response = await router.handle(try RouterTestSupport.request("GET", Self.path))
            #expect(response.status == 200)
            let active = try RouterTestSupport.jsonObject(response)
            #expect(active["pendingSubnet"] == nil)
            #expect(active["subnet"] as? String == Self.proposed)
            #expect(active["gateway"] as? String == "172.28.141.1")
            let updated = try await restarted.inspectNetwork("bridge").network
            #expect(updated.id == original.id)
            #expect(updated.enableIPv6 == original.enableIPv6)
            #expect(try await restarted.inspectNetwork("other").network.id == custom.id)
            #expect(try await restarted.inspectNetwork("other").network.subnet == custom.subnet)

            await restarted.prepareGateway()
            let ip = try await restarted.networkGateway.allocate(updated.id, key: "test")
            #expect(ip.description == "172.28.141.2")
            let id = try await RouterTestSupport.createContainer(router)
            #expect(try await restarted.inspectContainer(id).container.endpoints.first?.gateway == "172.28.141.1")
            let config = EngineManager.loadNetworks(from: await restarted.networkRoot)[original.id]
            #expect(config?.subnet == Self.proposed)
            #expect(config?.pendingIPv4Subnet == nil)
        }
    }

    @Test func startupLeavesConflictingPendingChangeUnapplied() async throws {
        try await TemporaryDirectory.with("macker-bridge-blocked") { store in
            do {
                let engine = try EngineManager(storePath: store)
                try await RouterTestSupport.importTagged(engine, repo: "alpine")
                _ = try await engine.saveDefaultBridgeSubnet(Self.proposed)
                // Simulate an older daemon ignoring the pending field while creating a container.
                try await engine.ignoreTestPendingBridge()
                _ = try await RouterTestSupport.createContainer(Router(engine: engine))
            }
            let restarted = try EngineManager(storePath: store)
            let settings = try await restarted.defaultBridgeSettings()
            #expect(settings.subnet == "172.17.0.0/16")
            #expect(settings.pendingSubnet == Self.proposed)
            #expect(settings.pendingError?.contains("attached containers") == true)
            #expect(try await restarted.inspectNetwork("bridge").containers.count == 1)
        }
    }

    @Test func failedWriteDoesNotPublishPendingSettings() async throws {
        try await withRouter { router, engine in
            let bridge = try await engine.inspectNetwork("bridge").network
            let config = await engine.networkRoot.appendingPathComponent(bridge.id).appendingPathComponent("config.json")
            // Force atomic replacement to fail without touching any real daemon files.
            try FileManager.default.removeItem(at: config)
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
            #expect(try await save(Self.proposed, on: router).status == 500)
            let settings = try await engine.defaultBridgeSettings()
            #expect(settings.subnet == bridge.subnet)
            #expect(settings.pendingSubnet == nil)
        }
    }

    @Test func rejectsInvalidAndOverlappingCIDRs() async throws {
        try await withRouter { router, engine in
            _ = try await engine.createNetwork(.init(name: "other", subnet: "172.24.15.0/24"))
            let malformed = await router.handle(try RouterTestSupport.request("PUT", Self.path, body: [:]))
            #expect(malformed.status == 400)
            for subnet in [
                "not a CIDR", "fd00::/64", "172.28.141.1/30", "172.28.141.0/031", "172.28.141.0/31",
                "127.0.0.0/24", "169.254.0.0/16", "172.19.0.0/24", "172.24.0.0/16", "172.24.15.0/25",
                "192.168.64.0/24", "10.42.0.0/15", "10.43.0.0/16",
            ] {
                let invalid = try await save(subnet, on: router)
                #expect(invalid.status == 400, "\(subnet)")
                #expect((try RouterTestSupport.jsonObject(invalid)["message"] as? String)?.isEmpty == false)
            }
            #expect(try await engine.defaultBridgeSettings().pendingSubnet == nil)
        }
    }

    @Test func rejectsStoppedAndHiddenContainersAndInFlightTransitions() async throws {
        try await withRouter { router, engine in
            try await RouterTestSupport.importTagged(engine, repo: "alpine")
            let id = try await RouterTestSupport.createContainer(router)
            try await engine.markTestContainerExited(id)
            let rejected = try await save(Self.proposed, on: router)
            #expect(rejected.status == 409)
            #expect((try RouterTestSupport.jsonObject(rejected)["message"] as? String)?.contains("stopped") == true)
            try await engine.disconnectNetwork("bridge", container: id, force: false)

            var spec = EngineContainerCreateSpec(image: "alpine:latest")
            spec.system = true
            let hidden = try await engine.createContainer(spec)
            #expect(try await engine.inspectNetwork("bridge").containers.isEmpty)
            #expect(try await save(Self.proposed, on: router).status == 409)
            try await engine.disconnectNetwork("bridge", container: hidden.id, force: false)

            await engine.setTestTransitionCount(1)
            let busy = try await save(Self.proposed, on: router)
            #expect(busy.status == 409)
            #expect((try RouterTestSupport.jsonObject(busy)["message"] as? String)?.contains("transition") == true)
            #expect(try await engine.defaultBridgeSettings().pendingSubnet == nil)
            await engine.setTestTransitionCount(0)
            #expect(try await save(Self.proposed, on: router).status == 200)

            let cancelled = await router.handle(try RouterTestSupport.request("DELETE", Self.path + "/pending"))
            #expect(cancelled.status == 200)
            #expect(try RouterTestSupport.jsonObject(cancelled)["pendingSubnet"] == nil)
            let persisted = EngineManager.loadNetworks(from: await engine.networkRoot).values.first { $0.name == "bridge" }
            #expect(persisted?.subnet == "172.17.0.0/16")
            #expect(persisted?.pendingIPv4Subnet == nil)
        }
    }
}

extension EngineManager {
    fileprivate func ignoreTestPendingBridge() throws {
        let bridge = try resolveNetwork("bridge")
        networks[bridge.id]?.pendingIPv4Subnet = nil
    }

    fileprivate func markTestContainerExited(_ id: String) throws {
        var container = try resolveContainer(id)
        container.state = "exited"
        saveContainer(container)
    }

    fileprivate func setTestTransitionCount(_ count: Int) {
        containerNetworkTransitions = count
    }
}
